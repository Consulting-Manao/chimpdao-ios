import Foundation
import stellarsdk

extension Error {
    /// Le texte technique d'une erreur (« Technical details », support) : sa description si elle en a une, sinon son
    /// nom et ses valeurs, jamais la phrase générique de `localizedDescription`.
    nonisolated var technicalDetails: String {
        (self as? LocalizedError)?.errorDescription ?? "\(self)"
    }
}

extension LedgerKeyXDR {
    /// La clé en XDR base64, comme `getLedgerEntries` la demande.
    var base64Key: String {
        get throws {
            guard let encoded = xdrEncoded else { throw StellarError.invalidResponse("could not encode ledger key") }
            return encoded
        }
    }
}

/// Erreurs réseau Stellar. Toutes remontent à l'écran avec leur texte d'origine.
enum StellarError: Error, Equatable {
    /// Le serveur RPC n'a pas répondu correctement.
    case rpc(String)
    /// La simulation a échoué ; le texte est celui du RPC (contient par exemple `Error(Contract, #200)`).
    case simulationFailed(String)
    /// Une lecture qui doit répondre n'a rendu aucune valeur (`simulateValue` du terminal).
    case noReturnValue(String)
    /// L'envoi a été refusé (`sendTransaction` en `ERROR`).
    case submitFailed(String)
    /// La transaction est incluse mais a échoué.
    case transactionFailed(hash: String, detail: String)
    /// Envoyée, mais pas confirmée dans le délai : **ne pas renvoyer**, vérifier d'abord dans l'explorateur.
    case notConfirmed(hash: String)
    /// `sendTransaction` n'a pas répondu (réseau coupé, délai) : la transaction est peut-être arrivée. Comme
    /// `notConfirmed` : **ne pas renvoyer**, vérifier d'abord. Le hash est calculé avant l'envoi.
    case sendUnanswered(hash: String, detail: String)
    /// Réponse inattendue.
    case invalidResponse(String)
    /// Aucun `recovery_id` n'est accepté : le contrat refuse la signature de la carte.
    case signatureRejected(String)

    /// `isContractTrap` du terminal (`lib/errors.ts`) : le contrat a refusé, par opposition à une panne réseau.
    var isContractTrap: Bool {
        guard case .simulationFailed(let message) = self else { return false }
        return message.range(
            of: #"Error\(Contract, #\d+\)|HostError|MissingValue|UnreachableCodeReached"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }
}

extension StellarError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .rpc(let detail): "Stellar RPC error: \(detail)"
        case .simulationFailed(let detail): "Simulation failed: \(detail)"
        case .noReturnValue(let what): "\(what) returned no value."
        case .submitFailed(let detail): "Submission refused: \(detail)"
        case .transactionFailed(let hash, let detail): "Transaction failed (\(hash)): \(detail)"
        case .notConfirmed(let hash): "Sent, but the network did not confirm it in time. Check the receipt before retrying: \(hash)"
        case .sendUnanswered(let hash, let detail): "Sent, but Stellar didn't answer (\(detail)). Check the receipt before retrying: \(hash)"
        case .invalidResponse(let detail): "Unexpected answer from Stellar: \(detail)"
        case .signatureRejected(let detail): "The contract rejected the card's signature: \(detail)"
        }
    }
}

/// Client Soroban minimal : construire, simuler, assembler, envoyer et attendre une transaction.
/// Portage de `soroban.ts` du terminal (`builderFor`, `simulateOutcome`, `simulateValue`,
/// `submit`) et de l'assemblage de `prepareTransaction` du SDK JS (`assembleTransaction`).
struct SorobanClient {
    let config: ChimpNetworkConfig
    private let server: SorobanServer

    /// Délai par appel RPC (`NET_CALL_MS` = 15 s) et délai total d'attente de confirmation (`NET_TOTAL_MS` = 60 s).
    nonisolated static let callTimeout: TimeInterval = 15
    static let confirmationBudget: Duration = .seconds(60)
    /// Durée de validité d'une transaction construite (`TX_TIMEOUT_S` = 60 s dans `chain/env.ts`).
    static let transactionTimeout: UInt64 = 60
    /// Ce que chaque transaction envoyée offre pour être incluse, en stroops : 0,0200200 XLM plutôt que le minimum de
    /// 100, pour passer quand les ledgers sont pleins (`INCLUSION_FEE` du terminal, `inclusion_fee` du Makefile des
    /// contrats). En période chargée, toutes les transactions d'un même groupe paient le même prix de dégagement : l'offre
    /// est un plafond, pas un prix. Les frais de ressources de la simulation s'y ajoutent. Les simulations gardent le
    /// minimum : elles ne sont jamais incluses.
    static let inclusionFee: UInt32 = 200_200

    /// Une seule session pour toute l'app : les connexions au RPC sont réutilisées d'un appel à
    /// l'autre au lieu d'être rouvertes (TLS) à chaque client créé. Un 429 du RPC y est attendu (`RPCGate`), qui borne
    /// lui-même l'attente et l'aller-retour.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = RPCGate.sessionTimeout
        configuration.protocolClasses = [RPCGateProtocol.self]
        return URLSession(configuration: configuration)
    }()

    init(config: ChimpNetworkConfig, session: URLSession = SorobanClient.session) {
        self.config = config
        server = SorobanServer(endpoint: config.endpoints.rpc.absoluteString, urlSession: session)
    }

    var network: Network { .custom(passphrase: config.passphrase) }

    /// Le plafond des ledgers annoncés par le RPC, d'après l'horloge du téléphone (revue de sécurité F3).
    var ledgerClock: LedgerClock { LedgerClock.shared(for: config) }

    // MARK: Construction

    /// Compte source avec son numéro de séquence à jour (`builderFor` : un `getAccount` neuf par transaction).
    func account(_ accountID: String) async throws -> Account {
        switch await server.getAccount(accountId: accountID) {
        case .success(let account): return account
        case .failure(let error): throw StellarError.rpc(Self.describe(error))
        }
    }

    /// Le plus grand numéro de ledger crédible (revue de sécurité F8) : bien au-delà de des siècles de ledgers, assez loin
    /// d'`UInt32.max` pour que « ledger + 120 » ou « ledger + 1 » ne dépassent jamais.
    static let maximumLedger: UInt32 = UInt32.max - 10_000_000

    /// Un numéro de ledger annoncé par le RPC, refusé s'il est négatif ou absurde (une réponse fausse ne fait jamais planter
    /// une addition sur elle).
    static func plausibleLedger(_ value: Int) throws -> UInt32 {
        guard value >= 0, value <= Int(maximumLedger) else { throw StellarError.invalidResponse("implausible ledger \(value)") }
        return UInt32(value)
    }

    /// Numéro du dernier ledger fermé (`getLatestLedger`), pour l'expiration des autorisations.
    func latestLedger() async throws -> UInt32 {
        switch await server.getLatestLedger() {
        // Revue de sécurité F3 (partie 1) : ce ledger fixe l'expiration des autorisations, il doit coller à l'horloge.
        case .success(let response): return try ledgerClock.checked(try Self.plausibleLedger(Int(response.sequence)))
        case .failure(let error): throw StellarError.rpc(Self.describe(error))
        }
    }

    /// Entrées du ledger (`getLedgerEntries`), dans l'ordre rendu par le RPC ; une entrée absente (expirée) n'y est pas.
    func ledgerEntries(_ base64Keys: [String]) async throws -> [LedgerEntry] {
        switch await server.getLedgerEntries(base64EncodedKeys: base64Keys) {
        case .success(let response): return response.entries
        case .failure(let error): throw StellarError.rpc(Self.describe(error))
        }
    }

    /// Le contrat existe-t-il déjà ? Lit l'entrée « instance » du contrat (`getContractData(address,
    /// scvLedgerKeyContractInstance)` dans `deployAccount`). Écart minimal : le terminal traite **toute** erreur
    /// comme « pas encore déployé » ; ici seule une réponse vide l'est, une panne réseau remonte.
    func isDeployed(_ contract: String) async throws -> Bool {
        let key = LedgerKeyXDR.contractData(LedgerKeyContractDataXDR(
            contract: try SCAddressXDR(contractId: contract),
            key: .ledgerKeyContractInstance,
            durability: .persistent
        ))
        return try await !ledgerEntries([key.base64Key]).isEmpty
    }

    /// Transaction à une seule opération d'appel de contrat, valable `transactionTimeout` secondes.
    func contractCall(
        source: Account,
        contract: String,
        function: String,
        arguments: [SCValXDR],
        auth: [SorobanAuthorizationEntryXDR] = []
    ) throws -> Transaction {
        let operation = try InvokeHostFunctionOperation.forInvokingContract(
            contractId: contract,
            functionName: function,
            functionArguments: arguments
        )
        operation.auth = auth
        return try singleOperation(source: source, operation: operation)
    }

    /// Transaction à une seule opération, offre d'inclusion `inclusionFee`, valable `transactionTimeout` secondes
    /// (`setTimeout(60)` du terminal).
    func singleOperation(source: Account, operation: InvokeHostFunctionOperation) throws -> Transaction {
        let now = UInt64(Date().timeIntervalSince1970)
        return try Transaction(
            sourceAccount: source,
            operations: [operation],
            memo: Memo.none,
            preconditions: TransactionPreconditions(timeBounds: TimeBounds(minTime: 0, maxTime: now + Self.transactionTimeout)),
            maxOperationFee: Self.inclusionFee
        )
    }

    // MARK: Simulation

    /// Simule ; lève `simulationFailed` avec le texte du RPC si l'appel échoue (`simulateOutcome`).
    /// `authMode` : `nil` = défaut du RPC (`enforce` dès qu'une entrée d'autorisation est jointe, `record` sinon).
    func simulate(_ transaction: Transaction, authMode: String? = nil) async throws -> SimulateTransactionResponse {
        let request = SimulateTransactionRequest(transaction: transaction, authMode: authMode)
        switch await server.simulateTransaction(simulateTxRequest: request) {
        case .success(let response):
            if let failure = Self.failure(of: response) { throw failure }
            return response
        case .failure(let error):
            throw StellarError.rpc(Self.describe(error))
        }
    }

    /// L'erreur d'une simulation : le texte du RPC, suivi de ce que l'hôte a dit dans ses événements de diagnostic.
    /// Les RPC ne rendent que la première ligne (`HostError: Error(Auth, InvalidAction)`) ; la raison n'est que dans
    /// `events`. C'est le cas d'une signature refusée par une Pocket ou un Main account : l'hôte enveloppe l'erreur de
    /// `__check_auth` en `Error(Auth, InvalidAction)`, et le code du contrat (`#402`, `#502`…) n'est que dans
    /// l'événement « failed account authentication with error » (relevé sur testnet le 2026-12-11).
    static func failure(of response: SimulateTransactionResponse) -> StellarError? {
        guard let error = response.error else { return nil }
        let diagnostics = diagnosticText((response.events ?? []).compactMap { try? DiagnosticEventXDR(xdr: $0) })
        return .simulationFailed(diagnostics.isEmpty ? error : "\(error) — \(diagnostics)")
    }

    /// Lecture seule : simule un appel et renvoie sa valeur, `nil` si la simulation n'a rendu aucune valeur.
    func read(source: Account, contract: String, function: String, arguments: [SCValXDR] = []) async throws -> SCValXDR? {
        // Une copie du compte : `Transaction` incrémente la séquence du compte qu'on lui donne.
        let copy = try Account(accountId: source.accountId, sequenceNumber: source.sequenceNumber)
        let response = try await simulate(try contractCall(source: copy, contract: contract, function: function, arguments: arguments))
        return response.results?.first?.value
    }

    /// Lecture qui doit répondre (`simulateValue`) : l'absence de valeur est une erreur, jamais « rien ».
    func readValue(source: Account, contract: String, function: String, arguments: [SCValXDR] = []) async throws -> SCValXDR {
        guard let value = try await read(source: source, contract: contract, function: function, arguments: arguments) else {
            throw StellarError.noReturnValue(function)
        }
        return value
    }

    // MARK: Assemblage et envoi

    /// `assembleTransaction` du SDK JS : données Soroban de la simulation, frais = frais de base + `minResourceFee`,
    /// et entrées d'autorisation de la simulation seulement si l'opération n'en porte pas déjà.
    func assemble(_ transaction: Transaction, with simulation: SimulateTransactionResponse) throws {
        guard let data = simulation.transactionData, let resourceFee = simulation.minResourceFee else {
            throw StellarError.invalidResponse("simulation returned no transaction data")
        }
        transaction.setSorobanTransactionData(data: data)
        transaction.addResourceFee(resourceFee: resourceFee)
        let existingAuth = (transaction.operations.first as? InvokeHostFunctionOperation)?.auth ?? []
        if existingAuth.isEmpty {
            transaction.setSorobanAuth(auth: simulation.sorobanAuth)
        }
    }

    /// `refitAuth` : re-simule en mode `enforce` une fois les signatures en place, pour que les ressources couvrent
    /// `__check_auth`, puis recalcule les frais : part classique inchangée + nouveaux frais de ressources.
    func refit(_ transaction: Transaction) async throws {
        let simulation: SimulateTransactionResponse
        do {
            simulation = try await simulate(transaction, authMode: "enforce")
        } catch StellarError.simulationFailed(let detail) {
            throw StellarError.simulationFailed("auth re-sim failed: \(detail)")
        }
        guard let data = simulation.transactionData else {
            throw StellarError.invalidResponse("auth re-sim returned no transaction data")
        }
        var previousResourceFee: Int64 = 0
        if case .sorobanTransactionData(let previous) = transaction.transactionXDR.ext {
            previousResourceFee = previous.resourceFee
        }
        let classicFee = Int64(transaction.fee) - previousResourceFee
        let total = classicFee + data.resourceFee
        guard total >= 0, total <= Int64(UInt32.max) else { throw StellarError.invalidResponse("fee out of range: \(total)") }
        transaction.setSorobanTransactionData(data: data)
        transaction.setFee(fee: UInt32(total))
    }

    /// `refitAndSubmit` : `refit`, enveloppe signée par le compte de frais, envoi et attente. Renvoie le hash.
    ///
    /// Pas de nouvelle tentative quand l'empreinte écrite dépasse celle déclarée (« exceeds amount specified ») : c'est
    /// à l'application que l'hôte le constate, la transaction est incluse et sa séquence consommée. La rejouer finirait en
    /// `tx_bad_seq`, et la reconstruire changerait le hash que « Check again » suit. L'erreur remonte avec son hash, et
    /// une nouvelle préparation reprend la bonne taille.
    func refitAndSubmit(_ transaction: Transaction, fee: FeeAccount, onSent: (() -> Void)? = nil) async throws -> String {
        try await refit(transaction)
        return try await submitAndWait(try fee.sign(transaction, network: network), onSent: onSent)
    }

    /// Pour les transactions sans signature de puce (déploiement d'un compte) : `prepareTransaction` puis envoi
    /// (`sendSoroban` du terminal). Simulation, assemblage, enveloppe signée par le compte de frais, envoi et attente.
    func prepareAndSubmit(_ transaction: Transaction, fee: FeeAccount) async throws -> String {
        try assemble(transaction, with: try await simulate(transaction))
        let signed = try fee.sign(transaction, network: network)
        return try await submitAndWait(signed)
    }

    /// Envoie une transaction déjà signée et attend son résultat (`submit` : 1ʳᵉ vérification à ~3 s,
    /// puis toutes les ~1 s, dans un budget total de 60 s). Renvoie le hash.
    /// `onSent` : appelé dès que le réseau a accepté la transaction, avant l'attente de la confirmation (affichage).
    func submitAndWait(_ transaction: Transaction, onSent: (() -> Void)? = nil) async throws -> String {
        // Hash calculé **avant** l'envoi : si `sendTransaction` ne répond pas, la transaction est peut-être partie,
        // et c'est ce hash qui permettra de vérifier, jamais un renvoi.
        let hash = try transaction.getTransactionHash(network: network)
        let sent: SendTransactionResponse
        switch await server.sendTransaction(transaction: transaction) {
        case .success(let response): sent = response
        case .failure(let error): throw StellarError.sendUnanswered(hash: hash, detail: Self.describe(error))
        }
        if sent.status == SendTransactionResponse.STATUS_ERROR {
            let diagnostics = Self.diagnosticText(sent.diagnosticEvents ?? [])
            let detail = sent.errorResultXdr ?? sent.error?.message ?? sent.status
            throw StellarError.submitFailed(diagnostics.isEmpty ? detail : "\(detail) — \(diagnostics)")
        }
        // Au-delà de ce point, la transaction est acceptée : plus aucune erreur ne doit laisser croire qu'elle n'est pas
        // partie. On suit le hash calculé ici (identique à `transactionId` quand la passphrase est la bonne).
        onSent?()

        let clock = ContinuousClock()
        let deadline = clock.now + Self.confirmationBudget
        var wait: Duration = .seconds(3)
        while clock.now < deadline {
            try await Task.sleep(for: wait)
            let polledAt = clock.now
            switch await server.getTransaction(transactionHash: hash) {
            case .success(let response):
                if response.status == GetTransactionResponse.STATUS_SUCCESS {
                    // De l'argent a bougé : toute lecture gardée est l'état d'avant (`invalidateReads` du terminal).
                    ReadCache.shared.invalidate()
                    return hash
                }
                if response.status == GetTransactionResponse.STATUS_FAILED {
                    // Le diagnostic est la seule chose qui dise *pourquoi* (et qui révèle une empreinte trop petite).
                    let events = (response.events?.diagnosticEventsXdr ?? []).compactMap { try? DiagnosticEventXDR(xdr: $0) }
                    let diagnostics = Self.diagnosticText(events)
                    throw StellarError.transactionFailed(hash: hash, detail: diagnostics.isEmpty ? (response.resultXdr ?? "no result") : diagnostics)
                }
            case .failure:
                // Une vérification ratée n'est pas un échec de la transaction : on réessaie jusqu'au délai.
                break
            }
            wait = max(.zero, .seconds(1) - (clock.now - polledAt))
        }
        throw StellarError.notConfirmed(hash: hash)
    }

    // MARK: Vérifications après un envoi (« Check again »)

    /// État d'une transaction envoyée, et jusqu'où le RPC a lu la chaîne au moment de la réponse.
    struct TransactionLookup: Equatable {
        enum Status: Equatable {
            case success
            /// Incluse mais échouée : rien n'a bougé (une transaction échoue en bloc).
            case failed(String)
            /// Inconnue du RPC : pas (encore) incluse, ou jamais arrivée.
            case notFound
        }

        let status: Status
        let latestLedger: UInt32
        /// Heure de fermeture de `latestLedger` (secondes depuis 1970, comme les bornes de temps d'une transaction).
        let latestLedgerCloseTime: UInt64
    }

    /// `getTransaction` une fois, sans attendre.
    private func transaction(_ hash: String) async throws -> GetTransactionResponse {
        switch await server.getTransaction(transactionHash: hash) {
        case .success(let response): return response
        case .failure(let error): throw StellarError.rpc(Self.describe(error))
        }
    }

    /// L'état d'une transaction, lu une fois, sans attendre.
    func lookUpTransaction(_ hash: String) async throws -> TransactionLookup {
        let response = try await transaction(hash)
        guard let closeTime = UInt64(response.latestLedgerCloseTime), response.latestLedger >= 0 else {
            throw StellarError.invalidResponse("getTransaction latest ledger \(response.latestLedger) closed at \(response.latestLedgerCloseTime)")
        }
        let status: TransactionLookup.Status = switch response.status {
        case GetTransactionResponse.STATUS_SUCCESS: .success
        case GetTransactionResponse.STATUS_FAILED: .failed(response.resultXdr ?? "no result")
        default: .notFound
        }
        return TransactionLookup(status: status, latestLedger: try Self.plausibleLedger(response.latestLedger), latestLedgerCloseTime: closeTime)
    }

    /// Enveloppe (base64) d'une transaction incluse, `nil` si le RPC ne la connaît pas.
    func transactionEnvelope(_ hash: String) async throws -> String? {
        let response = try await transaction(hash)
        return response.status == GetTransactionResponse.STATUS_NOT_FOUND ? nil : response.envelopeXdr
    }

    /// Valeur rendue par l'appel d'une transaction confirmée (par exemple les montants d'un swap), `nil` si elle n'est
    /// pas (ou plus) lisible. Ne sert qu'à l'affichage : l'issue d'une transaction se lit avec `lookUpTransaction`.
    func transactionReturnValue(_ hash: String) async throws -> SCValXDR? {
        let response = try await transaction(hash)
        return response.status == GetTransactionResponse.STATUS_SUCCESS ? response.resultValue : nil
    }

    /// Arguments passés à `function` de `contract` par une transaction réussie (`getTransaction`), enveloppe « fee bump »
    /// comprise. Sert à relire le message CCTP passé à `mint_and_forward` (Activity, D4). `nil` : transaction introuvable,
    /// échouée, ou qui appelle autre chose, dont l'auteur choisirait les arguments (un contrat à lui qui appelle ensuite le
    /// vrai).
    func invocationArguments(_ hash: String, contract: String, function: String) async throws -> [SCValXDR]? {
        let response = try await transaction(hash)
        guard response.status == GetTransactionResponse.STATUS_SUCCESS, let envelope = response.transactionEnvelope else { return nil }
        let body: TransactionXDR
        switch envelope {
        case .v1(let v1): body = v1.tx
        case .feeBump(let bump):
            guard case .v1(let inner) = bump.tx.innerTx else { return nil }
            body = inner.tx
        default: return nil
        }
        for operation in body.operations {
            if case .invokeHostFunctionOp(let invoke) = operation.body, case .invokeContract(let call) = invoke.hostFunction,
               call.functionName == function, try call.contractAddress.toStrKey() == contract {
                return call.args
            }
        }
        return nil
    }

    /// Dernier ledger fermé et son heure de fermeture (secondes depuis 1970).
    func latestLedgerInfo() async throws -> (sequence: UInt32, closeTime: UInt64) {
        switch await server.getLatestLedger() {
        case .success(let response):
            guard let text = response.closeTime, let closeTime = UInt64(text) else {
                throw StellarError.invalidResponse("getLatestLedger returned no close time")
            }
            return (try Self.plausibleLedger(Int(response.sequence)), closeTime)
        case .failure(let error):
            throw StellarError.rpc(Self.describe(error))
        }
    }

    /// Résultat d'une recherche d'événements : les transactions qui les ont émis, et la fenêtre que le RPC garde en
    /// mémoire (pour savoir si la recherche a vraiment tout couvert).
    struct EventScan: Equatable {
        let transactionHashes: [String]
        let oldestLedger: UInt32?
        let latestLedger: UInt32
    }

    /// Transactions qui ont émis un événement de `contract` dont les sujets correspondent à `topics` (XDR base64 ou `*`),
    /// des ledgers `startLedger` à `endLedger` inclus (`getEvents`, comme `backfillChainHistory`).
    ///
    /// Le RPC ne parcourt qu'une tranche de ledgers par requête (~10 000 sur testnet) : une page peut revenir **vide avec
    /// un curseur** au milieu de la fenêtre. On suit donc le curseur jusqu'à ce qu'il atteigne `endLedger` ; une page vide
    /// ne veut jamais dire « rien » tant que la fenêtre n'est pas couverte. Vérifié sur testnet le 2026-09-29 : première
    /// requête avec `startLedger` et `endLedger` (exclusif), les suivantes avec le curseur seul (« ledger ranges and cursor
    /// cannot both be set ») ; fenêtre couverte = curseur sur son dernier ledger.
    func eventTransactions(
        contract: String,
        topics: [String],
        startLedger: UInt32,
        endLedger: UInt32
    ) async throws -> EventScan {
        let filter = EventFilter(type: "contract", contractIds: [contract], topics: [TopicFilter(segmentMatchers: topics)])
        let range = try await contractEvents(filters: [filter], startLedger: startLedger, endLedger: endLedger)
        var hashes: [String] = []
        for event in range.events where !hashes.contains(event.transactionHash) {
            hashes.append(event.transactionHash)
        }
        return EventScan(transactionHashes: hashes, oldestLedger: range.oldestLedger, latestLedger: range.latestLedger)
    }

    /// Un événement de contrat tel que le RPC le rend (`getEvents`) : sujets et valeur en XDR base64, non décodés.
    struct ContractEvent: Equatable, Sendable {
        /// Identifiant unique de l'événement (`id` du RPC).
        let id: String
        /// Contrat qui a émis l'événement : fixé par Stellar, impossible à falsifier par un autre contrat.
        let contractID: String
        let ledger: UInt32
        /// Heure de fermeture du ledger (ISO 8601, `ledgerClosedAt`).
        let ledgerClosedAt: String
        let transactionHash: String
        let topics: [String]
        let value: String
    }

    /// Événements trouvés dans une fenêtre de ledgers, et la fenêtre que le RPC garde en mémoire.
    struct EventRange: Equatable, Sendable {
        let events: [ContractEvent]
        let oldestLedger: UInt32?
        let latestLedger: UInt32
        /// Dernier ledger lu en entier : la fin de la fenêtre, ou moins pour une lecture `partial` arrêtée en route.
        let covered: UInt32
    }

    /// Tous les événements qui correspondent à `filters` (5 au plus, chacun avec 5 motifs de sujets au plus), des ledgers
    /// `startLedger` à `endLedger` inclus, dans l'ordre de la chaîne (`getEvents`, comme `backfillChainHistory`).
    /// Même pagination que `eventTransactions` (voir plus haut) : le curseur est suivi jusqu'à couvrir la fenêtre.
    ///
    /// Au-delà de `maxEventPages` pages, une erreur ; ou, si `partial`, les événements des ledgers lus en entier, que le
    /// suivant reprend (revue de sécurité H6-a : n'importe qui peut verser des transferts à une adresse).
    func contractEvents(
        filters: [EventFilter],
        startLedger: UInt32,
        endLedger: UInt32,
        pageLimit: Int = 100,
        partial: Bool = false
    ) async throws -> EventRange {
        var events: [ContractEvent] = []
        var cursor: String?
        var reached = startLedger
        var latest: UInt32 = 0
        var oldest: UInt32?
        for _ in 0..<Self.maxEventPages {
            let response: GetEventsResponse
            switch await server.getEvents(
                startLedger: cursor == nil ? Int(startLedger) : nil,
                endLedger: cursor == nil ? Int(endLedger) + 1 : nil,
                eventFilters: filters,
                paginationOptions: PaginationOptions(cursor: cursor, limit: pageLimit)
            ) {
            case .success(let page): response = page
            case .failure(let error): throw StellarError.rpc(Self.describe(error))
            }
            latest = try Self.plausibleLedger(response.latestLedger)
            oldest = try response.oldestLedger.map { try Self.plausibleLedger($0) }
            // Avec le curseur seul, le RPC peut dépasser la fenêtre : on ne garde que ce qui est dedans.
            for event in response.events where event.ledger <= Int(endLedger) {
                events.append(ContractEvent(
                    id: event.id, contractID: event.contractId, ledger: UInt32(clamping: event.ledger),
                    ledgerClosedAt: event.ledgerClosedAt, transactionHash: event.txHash, topics: event.topic, value: event.value
                ))
            }
            let passedWindow = response.events.contains { $0.ledger > Int(endLedger) }
            guard let next = response.cursor, let at = Self.cursorLedger(next) else {
                throw StellarError.invalidResponse("getEvents returned no usable cursor")
            }
            if passedWindow || (response.events.count < pageLimit && at >= endLedger) {
                return EventRange(events: events, oldestLedger: oldest, latestLedger: latest, covered: endLedger)
            }
            cursor = next
            reached = at
        }
        // Le ledger du curseur n'est peut-être pas lu en entier : il est laissé à la lecture suivante.
        guard partial, reached > startLedger else {
            throw StellarError.invalidResponse("getEvents didn't cover ledgers \(startLedger) to \(endLedger)")
        }
        return EventRange(
            events: events.filter { $0.ledger < reached }, oldestLedger: oldest, latestLedger: latest, covered: min(reached - 1, endLedger)
        )
    }

    /// Ledger atteint par un curseur de `getEvents` (« TOID-index » : le TOID porte le numéro de ledger dans ses 32 bits
    /// de poids fort, comme les identifiants d'Horizon).
    static func cursorLedger(_ cursor: String) -> UInt32? {
        guard let toid = cursor.split(separator: "-").first.flatMap({ UInt64($0) }) else { return nil }
        return UInt32(exactly: toid >> 32)
    }

    /// Plafond de requêtes de `eventTransactions` (100 événements ou ~10 000 ledgers chacune).
    static let maxEventPages = 30

    /// `diagnosticText` : les messages de l'hôte dans les événements de diagnostic dont un sujet est `error`, écrits
    /// comme l'hôte les écrit (`failed account authentication with error: CB…, Error(Contract, #402)`). Les messages
    /// de plomberie (« escalating … ») ne disent rien de plus que l'erreur qu'ils accompagnent : ils sont omis.
    static func diagnosticText(_ events: [DiagnosticEventXDR]) -> String {
        events.compactMap { event -> String? in
            guard case .v0(let body) = event.event.body else { return nil }
            guard body.topics.contains(where: { $0.symbol == "error" }) else { return nil }
            let text = readable(body.data)
            return text.hasPrefix("escalating") ? nil : text
        }.joined(separator: "; ")
    }

    private static func readable(_ value: SCValXDR) -> String {
        switch value {
        case .symbol(let text), .string(let text): return text
        case .vec(let items?) where items.first.map({ if case .string = $0 { true } else { false } }) == true:
            return readable(items[0]) + ": " + items.dropFirst().map { readable($0) }.joined(separator: ", ")
        case .vec(let items): return "[" + (items ?? []).map { readable($0) }.joined(separator: ", ") + "]"
        case .u32(let number): return String(number)
        case .i32(let number): return String(number)
        case .address(let address): return (try? address.toStrKey()) ?? "?"
        case .error(.contract(let code)): return "Error(Contract, #\(code))"
        case .error(let error):
            // Comme l'hôte l'écrit : `Error(Auth, InvalidAction)`, `Error(Crypto, InvalidInput)`.
            guard let (type, code) = Mirror(reflecting: error).children.first.map({ ($0.label ?? "?", "\($0.value)") }) else { return "\(error)" }
            return "Error(\(type.prefix(1).uppercased() + type.dropFirst()), \(code.prefix(1).uppercased() + code.dropFirst()))"
        default: return value.xdrEncoded ?? "?"
        }
    }

    static func describe(_ error: SorobanRpcRequestError) -> String {
        switch error {
        case .requestFailed(let message): message
        case .errorResponse(let error): "\(error.code): \(error.message ?? "")"
        case .parsingResponseFailed(let message, _): message
        }
    }
}
