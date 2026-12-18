import Foundation
import stellarsdk

/// Un paiement signé par une carte : `SAC.transfer(from, to, montant)`, frais payés par ChimpDAO.
/// Portage de `payFromChipAccount` / `paySmartAccount`, découpé en trois
/// temps pour l'iPhone : **avant le tap** (réseau), **le tap** (fait par l'appelant avec `ChipSigner`),
/// **après le tap** (simulation, frais, envoi).
///
/// « Signer puis simuler », pour le Main account comme pour le wallet d'une carte (`AuthorizedCall`) : l'entrée est
/// déclarée, n'importe quel signataire du Main (enveloppé dans `AccountAuth`) ou la seule carte du wallet la signe, puis
/// une transaction neuve (séquence fraîche, 60 s de validité) la porte. La carte ne signe que l'entrée (réseau, nonce,
/// expiration, appel), jamais l'enveloppe : rien n'est à refaire signer.
struct PaymentClient {
    let client: SorobanClient
    let config: ChimpNetworkConfig

    /// Durée estimée d'un ledger, pour l'heure d'expiration d'une autorisation, affichée et attendue (`check`).
    /// Volontairement un peu longue (testnet ferme un ledger toutes les ~5 s) : l'heure annoncée arrive rarement trop tôt.
    static let estimatedLedgerSeconds: TimeInterval = 6

    enum PaymentError: Error, Equatable, LocalizedError {
        /// Solde insuffisant (`Insufficient XLM`). Rien n'est signé.
        case insufficientBalance(held: Decimal)
        /// Solde illisible : on ne dépense jamais sur un solde inconnu (« fail-closed »).
        case balanceUnknown
        /// Le compte G destinataire n'existe pas : le SAC ne le crée pas, le transfert échouerait après la carte.
        case destinationNotOpen
        /// Le destinataire n'a pas de ligne de confiance vers l'émetteur de cet actif : le transfert échouerait après la carte.
        case noTrustline(code: String)

        var errorDescription: String? {
            switch self {
            case .destinationNotOpen: "That address isn't open on Stellar yet, and a send from your account can't open it. Its owner opens it from another wallet first."
            case .noTrustline(let code): "That wallet can't receive \(code) yet: it has no \(code) trustline."
            case .insufficientBalance(let held): "Insufficient balance (\(held) units held)."
            case .balanceUnknown: "The balance couldn't be read, so nothing was signed."
            }
        }
    }

    // MARK: Avant le tap

    /// Main account ou wallet d'une carte : solde (refus s'il est insuffisant ou illisible), qui approuve (les cartes et
    /// passkeys du Main, ou la seule `card` du wallet), puis l'entrée `transfer` déclarée (`preSignedAuthEntry`) :
    /// exactement l'appel affiché, sans sous-appel.
    func prepare(
        from authorizer: CallAuthorizer, card: ChipPublicKey? = nil, token: String, destination: String, units: UInt64
    ) async throws -> PreparedPayment {
        async let held = SACClient(client: client).balance(token: token, holder: authorizer.address, source: try config.readAccount())
        async let approvers = IntegrationCallClient(client: client, config: config).approvers(for: authorizer, pocketCard: card)
        try Self.checkBalance(try await held, units: units)
        let declared = try SACClient.declareTransfer(
            token: token, from: authorizer.address, to: destination, units: units,
            passphrase: config.passphrase, currentLedger: try await client.latestLedger(), nonce: SorobanAuth.randomNonce()
        )
        return PreparedPayment(
            authorizer: authorizer, token: token, destination: destination, units: units,
            entry: declared.entry, digest: declared.digest, expirationLedger: declared.expirationLedger,
            preparedAtLedger: declared.preparedAtLedger, preparedAt: declared.preparedAt, approvers: try await approvers
        )
    }

    /// Avant le tap : le compte G destinataire (une adresse M se lit par son G ; un contrat n'a rien à vérifier) existe-t-il, et
    /// a-t-il une ligne de confiance vers `asset` (`nil` pour XLM) ? Une seule lecture du ledger. Une panne de lecture remonte
    /// telle quelle : jamais prise pour « absent ».
    func checkDestination(_ destination: String, trustline asset: Asset?) async throws {
        guard !destination.hasPrefix("C") else { return }
        let account = destination.hasPrefix("M") ? try destination.decodeMuxedAccount().ed25519AccountId : destination
        let id = try KeyPair(accountId: account).publicKey
        var keys = [LedgerKeyXDR.account(LedgerKeyAccountXDR(accountID: id))]
        let line = asset?.issuer?.accountId != account ? asset : nil
        if let line { keys.append(.trustline(LedgerKeyTrustLineXDR(accountID: id, asset: try line.toTrustlineAssetXDR()))) }
        let entries = try await client.ledgerEntries(try keys.map { try $0.base64Key })
        let kinds = entries.compactMap(\.valueXdr)
        guard kinds.contains(where: { if case .account = $0 { true } else { false } }) else { throw PaymentError.destinationNotOpen }
        if let line, !kinds.contains(where: { if case .trustline = $0 { true } else { false } }) {
            throw PaymentError.noTrustline(code: line.code ?? "")
        }
    }

    /// Juste avant d'ouvrir la session NFC : l'autorisation a-t-elle encore au moins 20 ledgers devant elle
    /// (`EXPIRATION_MARGIN_LEDGERS`) ? Sinon, il faut la préparer de nouveau (nouveau digest).
    func needsRefresh(_ prepared: PreparedPayment) async throws -> Bool {
        SorobanAuth.needsRefresh(expirationLedger: prepared.expirationLedger, currentLedger: try await client.latestLedger())
    }

    /// `if (held == null || held < amount) throw new Error("Insufficient …")`.
    static func checkBalance(_ held: Decimal?, units: UInt64) throws {
        guard let held else { throw PaymentError.balanceUnknown }
        guard held >= Decimal(units) else { throw PaymentError.insufficientBalance(held: held) }
    }

    // MARK: Après le tap

    /// Met la signature dans l'entrée (carte : `ChipAuth` pour une Pocket, `AccountAuth` pour le Main account ; passkey :
    /// `AccountAuth { key, Webauthn }`, Main seulement), construit la transaction (source = payeur de frais), la simule et
    /// l'assemble ; Infineon : `recovery_id` cherché par simulation (refus : `RecoveryIDSearch.RejectionCode`). Puis
    /// `refitAndSubmit` : frais par le compte de frais, envoi, attente. Renvoie le hash.
    ///
    /// Le compte de frais est lu d'abord, son erreur remonte telle quelle : rien n'est encore sorti du téléphone. Toute
    /// erreur ensuite est rendue dans un `PaymentFailure` qui porte la trace de l'envoi : l'entrée signée est sortie du
    /// téléphone (simulation), il faudra `check` pour savoir ce qu'il est devenu.
    func submit(
        _ prepared: PreparedPayment,
        signed: Approval,
        fee: FeeAccount,
        onProgress: ((PaymentProgress) -> Void)? = nil
    ) async throws -> String {
        var trace = prepared.trace
        onProgress?(.checking)
        let source = try await client.source(paidBy: fee)
        do {
            let transaction = try await AuthorizedCall.assembled(
                client: client, source: source, contract: prepared.token, function: "transfer",
                arguments: try SACClient.transferArguments(from: prepared.from, to: prepared.destination, units: prepared.units),
                entry: prepared.entry, approval: signed, approvers: prepared.approvers, pocket: prepared.authorizer.isPocket
            )
            trace.transactionMaxTime = transaction.preconditions?.timeBounds?.maxTime
            onProgress?(.sending)
            return try await client.refitAndSubmit(transaction, fee: fee) { onProgress?(.confirming) }
        } catch {
            trace.transactionHash = Self.sentHash(in: error)
            throw PaymentFailure(trace: trace, underlying: error)
        }
    }

    /// Hash d'une transaction peut-être partie, porté par l'erreur. `submitFailed` (refusée à l'envoi) n'en a pas besoin :
    /// cette transaction-là ne sera jamais incluse.
    static func sentHash(in error: Error) -> String? {
        switch error {
        case StellarError.notConfirmed(let hash), StellarError.sendUnanswered(let hash, _), StellarError.transactionFailed(let hash, _):
            hash
        default:
            nil
        }
    }

    // MARK: « Check again »

    /// Que sait-on de ce paiement ? Décision de Barth (2026-09-29) :
    /// 1. notre transaction est confirmée → `sent` ;
    /// 2. elle peut encore être incluse (le dernier ledger lu par le RPC a fermé avant sa limite de 60 s) → `pending` ;
    /// 3. elle ne passera plus, mais l'autorisation signée reste valable jusqu'à son ledger d'expiration : n'importe qui
    ///    l'ayant vue (RPC) pourrait encore la soumettre dans une autre transaction → `waiting` ;
    /// 4. le ledger d'expiration est fermé : on cherche **notre autorisation** (son nonce) dans toutes les transactions
    ///    qui ont fait bouger de l'argent depuis `from` entre la préparation et l'expiration. Trouvée → `sent` avec cette
    ///    transaction ; absente et historique complet → `nothingSent` (certain) ; historique incomplet → `undetermined`.
    func check(_ trace: PaymentTrace) async throws -> PaymentCheck {
        try await Self.check(trace, ledger: client)
    }

    static func check(_ trace: PaymentTrace, ledger: some PaymentLedger, now: Date = .now) async throws -> PaymentCheck {
        let latest: (sequence: UInt32, closeTime: UInt64)
        if let hash = trace.transactionHash {
            let lookup = try await ledger.lookUpTransaction(hash)
            if lookup.status == .success { return .sent(hash: hash) }
            if lookup.status == .notFound, lookup.latestLedgerCloseTime <= trace.transactionMaxTime ?? .max {
                return .pending
            }
            latest = (lookup.latestLedger, lookup.latestLedgerCloseTime)
        } else {
            latest = try await ledger.latestLedgerInfo()
        }
        if latest.sequence <= trace.expirationLedger {
            return .waiting(
                untilLedger: trace.expirationLedger,
                estimatedEnd: estimatedClose(of: trace.expirationLedger + 1, latest: latest)
            )
        }
        let scan = try await ledger.eventTransactions(
            contract: trace.token,
            topics: try transferTopics(from: trace.eventSender ?? trace.from, to: trace.eventRecipient),
            startLedger: trace.preparedAtLedger,
            endLedger: trace.expirationLedger
        )
        guard let oldest = scan.oldestLedger, oldest <= trace.preparedAtLedger, scan.latestLedger > trace.expirationLedger else {
            return .undetermined("Stellar RPC no longer keeps ledgers \(trace.preparedAtLedger) to \(trace.expirationLedger)")
        }
        for hash in scan.transactionHashes {
            guard let envelope = try await ledger.transactionEnvelope(hash) else {
                return .undetermined("transaction \(hash) is not readable")
            }
            if try self.envelope(envelope, contains: trace.nonce, from: trace.from) { return .sent(hash: hash) }
        }
        // Revue de sécurité X-6470312e3e : l'expiration et l'historique viennent du RPC. Tant que, d'après l'horloge du
        // téléphone, ses ledgers n'ont pas fermé, rien n'est conclu : un RPC qui garde l'autorisation ne fait pas signer une
        // seconde fois. Compté au rythme estimé, pas au plus rapide : l'autorisation vivrait encore quelques minutes. Une
        // horloge reculée depuis la signature ne dit rien. Reste un RPC qui annonçait déjà un faux ledger à la préparation, ou
        // qui cache un paiement passé : seule une seconde source le verrait.
        if let preparedAt = trace.preparedAt, preparedAt <= now {
            let expiry = preparedAt + (Double(trace.expirationLedger) - Double(trace.preparedAtLedger)) * estimatedLedgerSeconds
            if now < expiry { return .waiting(untilLedger: trace.expirationLedger, estimatedEnd: expiry) }
        }
        return .nothingSent
    }

    /// Heure estimée de fermeture d'un ledger, à partir du dernier ledger fermé.
    static func estimatedClose(of ledger: UInt32, latest: (sequence: UInt32, closeTime: UInt64)) -> Date {
        let ledgersLeft = ledger > latest.sequence ? Double(ledger - latest.sequence) : 0
        return Date(timeIntervalSince1970: TimeInterval(latest.closeTime) + ledgersLeft * estimatedLedgerSeconds)
    }

    /// Sujets d'un événement `transfer` d'un SAC dont l'expéditeur est `from` (`["transfer", from, to, actif]`,
    /// comme les filtres de `backfillChainHistory`) : XDR base64, `*` pour « n'importe lequel ».
    static func transferTopics(from: String, to: String? = nil) throws -> [String] {
        guard let name = SCValXDR.symbol("transfer").xdrEncoded,
              let sender = SCValXDR.address(try SACClient.address(from)).xdrEncoded else {
            throw StellarError.invalidResponse("could not encode the transfer topics")
        }
        guard let to else { return [name, sender, "*", "*"] }
        guard let recipient = SCValXDR.address(try SACClient.address(to)).xdrEncoded else {
            throw StellarError.invalidResponse("could not encode the transfer topics")
        }
        return [name, sender, recipient, "*"]
    }

    /// L'enveloppe (base64, simple ou « fee bump ») contient-elle une entrée d'autorisation de `from` avec ce nonce ?
    /// Un nonce ne sert qu'une fois par adresse : c'est la signature de notre carte qui a été utilisée.
    static func envelope(_ base64: String, contains nonce: Int64, from: String) throws -> Bool {
        let operations: [OperationXDR] = switch try TransactionEnvelopeXDR(fromBase64: base64) {
        case .v0(let envelope): envelope.tx.operations
        case .v1(let envelope): envelope.tx.operations
        case .feeBump(let envelope):
            switch envelope.tx.innerTx {
            case .v1(let inner): inner.tx.operations
            }
        }
        for operation in operations {
            guard case .invokeHostFunctionOp(let invoke) = operation.body else { continue }
            for entry in invoke.auth {
                guard let credentials = try? SorobanAuth.addressCredentials(entry) else { continue }
                if credentials.nonce == nonce, try credentials.address.toStrKey() == from { return true }
            }
        }
        return false
    }
}

/// Lectures dont « Check again » a besoin. `SorobanClient` dans l'app, un faux dans les tests.
protocol PaymentLedger {
    func lookUpTransaction(_ hash: String) async throws -> SorobanClient.TransactionLookup
    func latestLedgerInfo() async throws -> (sequence: UInt32, closeTime: UInt64)
    func eventTransactions(contract: String, topics: [String], startLedger: UInt32, endLedger: UInt32) async throws -> SorobanClient.EventScan
    func transactionEnvelope(_ hash: String) async throws -> String?
}

extension SorobanClient: PaymentLedger {}

/// Ce qui est prêt avant le tap : l'entrée à faire signer, son digest, et les cartes qui peuvent la signer.
struct PreparedPayment {
    let authorizer: CallAuthorizer
    /// SAC de l'actif.
    let token: String
    /// Adresse G, M ou C du destinataire.
    let destination: String
    /// Montant en unités on-chain (7 décimales).
    let units: UInt64
    /// Entrée à signer : expiration posée, signature vide.
    let entry: SorobanAuthorizationEntryXDR
    /// Les 32 octets que la carte signera.
    let digest: Data
    let expirationLedger: UInt32
    /// Ledger connu à la préparation : l'autorisation n'a pas pu servir avant.
    let preparedAtLedger: UInt32
    let preparedAt: Date
    /// Qui peut approuver : les cartes et passkeys du Main, ou la carte de la Pocket. Les cartes sont vérifiées **avant**
    /// tout PIN.
    let approvers: Approvers

    var from: String { authorizer.address }

    var trace: PaymentTrace {
        let nonce = (try? SorobanAuth.addressCredentials(entry))?.nonce ?? 0
        return PaymentTrace(
            token: token, from: from, destination: destination, units: units, nonce: nonce,
            preparedAtLedger: preparedAtLedger, expirationLedger: expirationLedger, preparedAt: preparedAt
        )
    }
}

/// Où en est l'envoi après le tap (écran « Sending… »).
enum PaymentProgress: Equatable, Sendable {
    /// Simulation avec la signature de la carte (et recherche du `recovery_id`).
    case checking
    /// Frais signés par le compte de frais, puis envoi.
    case sending
    /// Accepté par le réseau, en attente de confirmation.
    case confirming
}

/// Ce qu'il faut garder d'un paiement après le tap pour « Check again » : rien de secret (des adresses, un montant,
/// un nonce public et des numéros de ledger). Enregistrable sur le téléphone tant que l'issue est incertaine.
struct PaymentTrace: Equatable, Sendable, Codable {
    let token: String
    let from: String
    let destination: String
    let units: UInt64
    /// Nonce de l'entrée signée : il identifie notre autorisation dans n'importe quelle transaction.
    let nonce: Int64
    let preparedAtLedger: UInt32
    /// Dernier ledger où l'autorisation signée peut encore être utilisée.
    let expirationLedger: UInt32
    /// L'heure du téléphone au ledger de la préparation. Optionnelle : une trace gardée avant reste lisible.
    var preparedAt: Date? = nil
    /// Hash de notre transaction, si elle a peut-être été envoyée.
    var transactionHash: String?
    /// Limite de temps de notre transaction (secondes depuis 1970) : au-delà, elle ne peut plus être incluse.
    var transactionMaxTime: UInt64?
    /// Transfert à chercher quand ce n'est pas l'autorisateur qui envoie l'actif (retrait d'un vault : le vault paie le
    /// tiroir). `nil` : un transfert envoyé par `from` (envoi, dépôt, swap). Le nonce est toujours celui de `from`.
    /// Optionnels : une trace gardée avant reste lisible.
    var eventSender: String? = nil
    var eventRecipient: String? = nil
}

/// Un échec **après** le tap : l'autorisation signée a pu sortir du téléphone. `trace` sert à `PaymentClient.check`.
struct PaymentFailure: Error, LocalizedError {
    let trace: PaymentTrace
    let underlying: Error

    var errorDescription: String? {
        underlying.technicalDetails
    }
}

/// Réponse de « Check again ».
enum PaymentCheck: Equatable {
    /// L'argent est parti, par cette transaction.
    case sent(hash: String)
    /// Notre transaction peut encore être incluse : revérifier dans un instant.
    case pending
    /// Notre transaction ne passera plus, mais l'autorisation signée reste valable jusqu'au ledger `untilLedger` inclus.
    /// « Not sent. Please wait until {heure} before trying again » : aucun renvoi possible avant.
    case waiting(untilLedger: UInt32, estimatedEnd: Date)
    /// Certain : l'autorisation a expiré sans avoir servi.
    case nothingSent
    /// Impossible de trancher (historique du RPC trop court) : vérifier dans l'explorateur.
    case undetermined(String)
}
