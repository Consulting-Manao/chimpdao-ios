import Foundation
import stellarsdk

/// Un appel d'intégration (swap, dépôt, retrait, lot du router) autorisé par une carte : portage de `earnSignedCall`,
/// découpé pour l'iPhone en **avant le tap** (réseau) et **après
/// le tap** (signature posée, simulation, frais, envoi), comme le paiement (`PaymentClient`).
///
/// « Signer puis simuler » pour tout autorisateur (`AuthorizedCall`) : l'arbre déclaré par l'adaptateur devient l'entrée,
/// signée avant toute simulation, par le Main account (ses cartes et passkeys) ou par la seule carte d'une Pocket.
///
/// Écart assumé avec le terminal : un seul autorisateur par appel. Un lot avec cosignataire (déplacer une position entre
/// une Pocket et le Main account) n'est pas pris en charge ici : il demanderait plusieurs entrées et plusieurs
/// `recovery_id` cherchés par simulation (pas de bibliothèque secp256k1 dans l'app). Aucun livrable de la tranche 2 n'en a
/// besoin ; un swap puis un dépôt passent par un lot du router sous un seul autorisateur.
struct IntegrationCallClient {
    let client: SorobanClient
    let config: ChimpNetworkConfig

    enum SigningError: Error, Equatable, LocalizedError {
        /// L'autorisation expire dans moins de 20 ledgers (~2 min), ou a déjà expiré : à préparer de nouveau, rien n'est signé
        /// ni envoyé (`EXPIRATION_MARGIN_LEDGERS`).
        case authorizationExpiring(expirationLedger: UInt32, currentLedger: UInt32)
        /// Plus d'un arbre à signer (lot avec cosignataire) : pas pris en charge.
        case cosignersNotSupported
        /// Un appel d'une Pocket sans la carte qui la signe : erreur de programmation, rien n'est préparé.
        case noPocketCard(String)

        var errorDescription: String? {
            switch self {
            case .authorizationExpiring(let expiration, let current):
                "The authorization expires at ledger \(expiration) (now \(current)): prepare it again before signing."
            case .cosignersNotSupported: "A call signed by more than one balance isn't supported."
            case .noPocketCard(let pocket): "No card given for the wallet \(pocket)."
            }
        }
    }

    // MARK: Avant le tap

    /// L'arbre que `authorizer` signe pour `call` (un lot du router si `legs` est donné), déclaré par la forme de
    /// l'adaptateur. Refus avant tout réseau si la forme ne revendique pas l'appel.
    static func declaredInvocation(
        call: ContractCall,
        legs: [ContractCall]? = nil,
        authorizer: CallAuthorizer,
        shape: any AuthShape
    ) throws -> SorobanAuthorizedInvocationXDR {
        let declared = try DeclaredInvocations.build(root: call, legs: legs, authorizers: [authorizer], shape: shape)
        guard declared.count == 1, let only = declared.first else { throw SigningError.cosignersNotSupported }
        return only.invocation
    }

    /// Prépare l'autorisation de `call` : l'arbre déclaré (`AuthorizedCall.declare`) et qui peut l'approuver.
    func prepare(
        call: ContractCall,
        legs: [ContractCall]? = nil,
        authorizer: CallAuthorizer,
        shape: any AuthShape,
        pocketCard: ChipPublicKey? = nil
    ) async throws -> PreparedIntegrationCall {
        let invocation = try Self.declaredInvocation(call: call, legs: legs, authorizer: authorizer, shape: shape)
        async let approvers = approvers(for: authorizer, pocketCard: pocketCard)
        let declared = try await AuthorizedCall.declare(invocation, authorizer: authorizer.address, client: client, passphrase: config.passphrase)
        return PreparedIntegrationCall(authorizer: authorizer, call: call, declared: declared, approvers: try await approvers)
    }

    /// Qui approuve pour `authorizer` : les cartes et passkeys du Main, lues sur la chaîne, ou la seule carte d'une Pocket.
    func approvers(for authorizer: CallAuthorizer, pocketCard: ChipPublicKey?) async throws -> Approvers {
        switch authorizer {
        case .account(let account):
            return try await ChimpAccountClient(client: client, config: config).approvers(account: account, source: try config.readAccount())
        case .pocket(let pocket):
            guard let pocketCard else { throw SigningError.noPocketCard(pocket) }
            return Approvers(cards: [pocketCard])
        }
    }

    /// Juste avant d'ouvrir la session NFC : refus si l'autorisation a moins de 20 ledgers devant elle.
    static func checkFresh(expirationLedger: UInt32, currentLedger: UInt32) throws {
        if SorobanAuth.needsRefresh(expirationLedger: expirationLedger, currentLedger: currentLedger) {
            throw SigningError.authorizationExpiring(expirationLedger: expirationLedger, currentLedger: currentLedger)
        }
    }

    func checkFresh(_ prepared: PreparedIntegrationCall) async throws {
        try Self.checkFresh(expirationLedger: prepared.expirationLedger, currentLedger: try await client.latestLedger())
    }

    // MARK: Après le tap

    /// Met l'approbation dans l'entrée (`AuthorizedCall.assembled` : carte ou passkey, refus si elle ne vient pas de
    /// `approvers`), puis frais par le compte de frais, envoi, attente. Renvoie le hash. Refus si l'autorisation a déjà
    /// expiré.
    ///
    /// Comme `PaymentClient.submit` : le compte de frais est lu d'abord (son erreur remonte telle quelle, rien n'est sorti),
    /// puis toute erreur est rendue dans un `PaymentFailure` qui porte `trace` (complétée de la
    /// limite de temps et du hash de la transaction) ; l'entrée signée a pu sortir du téléphone, l'issue se vérifie avec
    /// `PaymentClient.check` (le nonce de l'entrée identifie notre autorisation dans n'importe quelle transaction).
    func submit(
        _ prepared: PreparedIntegrationCall,
        signed: Approval,
        trace: PaymentTrace,
        fee: FeeAccount,
        onProgress: ((PaymentProgress) -> Void)? = nil
    ) async throws -> String {
        var trace = trace
        let source = try await client.source(paidBy: fee)
        do {
            return try await sendSigned(prepared, signed: signed, fee: fee, source: source, onProgress: onProgress) { maxTime in
                trace.transactionMaxTime = maxTime
            }
        } catch {
            trace.transactionHash = PaymentClient.sentHash(in: error)
            throw PaymentFailure(trace: trace, underlying: error)
        }
    }

    /// Le cœur de `submit`, sans trace de paiement : autorisation pas expirée, transaction assemblée, frais, envoi,
    /// attente. Les erreurs remontent telles quelles.
    /// Sert aussi aux mises à jour du code (`ContractUpdateClient`), qui se vérifient en relisant le contrat.
    func sendSigned(
        _ prepared: PreparedIntegrationCall,
        signed: Approval,
        fee: FeeAccount,
        source: Account,
        onProgress: ((PaymentProgress) -> Void)? = nil,
        onAssembled: (UInt64?) -> Void = { _ in }
    ) async throws -> String {
        onProgress?(.checking)
        let current = try await client.latestLedger()
        guard current < prepared.expirationLedger else {
            throw SigningError.authorizationExpiring(expirationLedger: prepared.expirationLedger, currentLedger: current)
        }
        let transaction = try await AuthorizedCall.assembled(
            client: client, source: source,
            contract: prepared.call.contract, function: prepared.call.function, arguments: prepared.call.arguments,
            entry: prepared.entry, approval: signed, approvers: prepared.approvers, pocket: prepared.authorizer.isPocket
        )
        onAssembled(transaction.preconditions?.timeBounds?.maxTime)
        onProgress?(.sending)
        return try await client.refitAndSubmit(transaction, fee: fee) { onProgress?(.confirming) }
    }
}

/// Ce qui est prêt avant le tap : l'appel, l'entrée à faire signer, son digest, et les cartes qui peuvent la signer.
struct PreparedIntegrationCall {
    let authorizer: CallAuthorizer
    /// L'appel racine (simple, ou `batch` du router).
    let call: ContractCall
    /// Entrée à signer : expiration posée, signature vide.
    let entry: SorobanAuthorizationEntryXDR
    /// Les 32 octets que la carte signera.
    let digest: Data
    let expirationLedger: UInt32
    /// Ledger connu à la préparation : l'autorisation n'a pas pu servir avant.
    let preparedAtLedger: UInt32
    let preparedAt: Date
    /// Qui peut approuver : les cartes et passkeys du Main, ou la carte de la Pocket.
    let approvers: Approvers

    init(authorizer: CallAuthorizer, call: ContractCall, declared: DeclaredAuthorization, approvers: Approvers) {
        self.authorizer = authorizer
        self.call = call
        entry = declared.entry
        digest = declared.digest
        expirationLedger = declared.expirationLedger
        preparedAtLedger = declared.preparedAtLedger
        preparedAt = declared.preparedAt
        self.approvers = approvers
    }

    var nonce: Int64 {
        (try? SorobanAuth.addressCredentials(entry))?.nonce ?? 0
    }

    /// La trace de « Check again » : `token` est l'actif que l'autorisateur fait partir (ses `transfer` sont relus pour
    /// trouver notre nonce), `destination` et `units` ce qui part, pour l'affichage.
    func trace(token: String, destination: String, units: UInt64) -> PaymentTrace {
        PaymentTrace(
            token: token, from: authorizer.address, destination: destination, units: units, nonce: nonce,
            preparedAtLedger: preparedAtLedger, expirationLedger: expirationLedger, preparedAt: preparedAt
        )
    }
}
