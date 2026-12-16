import Foundation
import stellarsdk

/// Étapes de la création du compte, dans l'ordre.
enum CreationStep: Int, CaseIterable, Comparable, Sendable {
    /// Preuve de possession (avant tout ce qui coûte au payeur de frais).
    case checkingCard
    /// Déploiement du Main account (payé par le compte de frais de sa passkey).
    case creatingAccount
    /// `pocket.set_owner(Main account)` (payé par le compte de frais).
    case linkingCard
    /// Relecture sur la chaîne : la Pocket pointe vers le compte et le compte connaît la carte.
    case confirming

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct CreationResult: Equatable, Sendable {
    let account: String
    /// Hash du déploiement, `nil` s'il était déjà fait (reprise).
    let deploymentHash: String?
    /// Hash de `set_owner`, `nil` si la carte pointait déjà vers le compte (reprise).
    let linkHash: String?
}

enum AccountCreationError: Error, Equatable, LocalizedError {
    /// La signature `set_owner` de la carte expire bientôt ou a expiré : il faut un nouveau tap.
    case signatureExpired
    /// Tout a été envoyé, mais la relecture ne montre pas encore le résultat attendu.
    case notConfirmedOnChain(String)
    /// L'adresse prévue porte déjà un compte qui ne liste pas cette carte (une naissance par passkey a pris ce sel) :
    /// rien n'est lié. Ce compte s'ouvre avec sa passkey, et la carte s'y ajoute depuis Cards.
    case addressTaken(String)

    var errorDescription: String? {
        switch self {
        case .signatureExpired: "The card's signature for the link has expired. A new tap is needed."
        case .notConfirmedOnChain(let detail): "Sent, but not visible on Stellar yet: \(detail)"
        case .addressTaken: "An account made with your passkey already uses this address. Sign in with that passkey, then add this card from Cards."
        }
    }
}

/// Ce dont la création a besoin sur la chaîne. Implémenté par `ChainAccountCreation` (réseau de la session, compte de frais)
/// et par de faux services dans les tests (reprise, erreurs).
protocol AccountCreationChain {
    func verifyPossession(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws
    func isDeployed(_ account: String) async throws -> Bool
    /// Déploie le Main account ; renvoie le hash.
    func deployAccount(_ plan: AccountSetupPlan) async throws -> String
    func pocketOwner(_ pocket: String) async throws -> String
    func latestLedger() async throws -> UInt32
    /// Envoie `set_owner` (ordre 1, `recovery_id` par simulation) ; renvoie le hash.
    func linkCard(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws -> String
    /// Avant `set_owner` : signe la politique `Manual` (`signed`, 3e signature du tap) et la fait suivre au code.
    func setManualPolicy(_ plan: AccountSetupPlan, signed: ChipSignedDigest?) async throws
    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool
}

/// La création, pas à pas. Chaque étape relit la chaîne et **se saute si elle est déjà faite** (`ceremonies.ts` :
/// « a failed run resumes instead of duplicating ») : relancer après une coupure reprend là où ça s'est arrêté.
///
/// La preuve de possession se saute aussi, mais seulement quand **les deux envois** sont déjà faits : c'est le seul
/// cas où la reprise ne coûte rien au payeur de frais, donc le seul où elle n'a plus rien à protéger. L'étape 4
/// continue d'exiger que le compte liste bien cette carte, et `plan.account` est **dérivée** du sel et du payeur
/// (`predictedAddress`) : on ne peut pas se faire ouvrir le compte de quelqu'un d'autre.
struct AccountCreator {
    let chain: AccountCreationChain

    func create(
        _ plan: AccountSetupPlan,
        signatures: [ChipSignedDigest],
        progress: (CreationStep) -> Void
    ) async throws -> CreationResult {
        guard signatures.count == plan.digests.count else { throw AccountSetupError.missingSignatures(signatures.count) }

        progress(.checkingCard)
        // Les deux lectures qui gardent les étapes 2 et 3, faites ici une fois pour toutes. Elles disent aussi s'il
        // reste quelque chose **à payer** — et donc si la preuve de possession a encore un objet.
        let isDeployed = try await chain.isDeployed(plan.account)
        let isLinked = try await chain.pocketOwner(plan.pocket) == plan.account
        if !isDeployed || !isLinked {
            try await chain.verifyPossession(plan, signed: signatures[0])
        }
        // Sinon : les deux envois vont se sauter, la reprise ne dépense rien, et il n'y a plus de clé « simplement
        // annoncée » à refuser — le compte existe et l'étape 4 va exiger qu'il liste cette carte. Revérifier la
        // possession ne protégerait plus rien, et c'est la seule étape sans garde d'état : une reprise ne doit pas
        // dépendre d'elle. (L'`Error(Auth, InvalidAction)` vu sur le mainnet le 2026-12-11 venait de `set_owner` :
        // la recherche du `recovery_id` ne reconnaissait pas le refus de la Pocket, que l'hôte enveloppe ainsi ;
        // voir `SorobanClient.failure(of:)`.)

        progress(.creatingAccount)
        var deploymentHash: String?
        if !isDeployed {
            deploymentHash = try await chain.deployAccount(plan)
        } else if !isLinked, try await !chain.hasCard(account: plan.account, publicKey: plan.card.publicKey) {
            // Notre déploiement liste toujours la carte : un compte déjà là qui ne la liste pas n'est pas le nôtre.
            throw AccountCreationError.addressTaken(plan.account)
        }

        progress(.linkingCard)
        var linkHash: String?
        if !isLinked {
            // La signature de la carte ne vaut que 120 ledgers : trop près de la fin, l'envoi échouerait.
            if plan.setOwner.needsRefresh(currentLedger: try await chain.latestLedger()) {
                throw AccountCreationError.signatureExpired
            }
            // `Manual` d'abord : un échec arrête avant le lien, jamais une carte liée qui suivrait la flotte sans l'avoir
            // choisi (CLIENT-INTEGRATION §6.9, comme `provision:card` du terminal).
            try await chain.setManualPolicy(plan, signed: plan.policy.map { _ in signatures[2] })
            linkHash = try await chain.linkCard(plan, signed: signatures[1])
        }

        progress(.confirming)
        guard try await chain.pocketOwner(plan.pocket) == plan.account else {
            throw AccountCreationError.notConfirmedOnChain("the card doesn't point to the account yet")
        }
        guard try await chain.hasCard(account: plan.account, publicKey: plan.card.publicKey) else {
            throw AccountCreationError.notConfirmedOnChain("the account doesn't list the card yet")
        }
        return CreationResult(account: plan.account, deploymentHash: deploymentHash, linkHash: linkHash)
    }
}

/// Branché sur `Core/` : lectures et simulations sur le réseau de la session, envois payés par le compte de frais du plan.
struct ChainAccountCreation: AccountCreationChain {
    let config: ChimpNetworkConfig

    private var client: SorobanClient { SorobanClient(config: config) }

    func verifyPossession(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws {
        let client = client
        let nfcNft = NfcNftClient(client: client, defaultContract: config.contracts.nfcNft, collection: config.contracts.collection)
        try await CardPossession.verify(
            card: plan.card, challenge: plan.challenge, signed: signed,
            nfcNft: nfcNft, nftContract: plan.nftContract, source: try config.readAccount()
        )
    }

    func isDeployed(_ account: String) async throws -> Bool {
        try await client.isDeployed(account)
    }

    func deployAccount(_ plan: AccountSetupPlan) async throws -> String {
        let client = client
        let fees = try Self.fees(plan)
        let fleet = try await FleetClient.readFleet(
            ChainFleetReader(reader: SimulationReader(client: client, source: config.legacyDeployer), factory: config.contracts.factory)
        )
        let transaction = try await ChimpAccountClient(client: client, config: config).deployTransaction(
            card: plan.card, passkeys: [fees.passkey], salt: plan.accountSalt,
            wasmHash: try PasskeyAccountBirth.birthWasmHash(fleet: fleet), fee: fees.fee
        )
        return try await client.prepareAndSubmit(transaction, feeSigner: fees.fee)
    }

    /// Une vraie création a toujours sa passkey et son compte de frais ; seule la répétition à blanc s'en passe.
    private static func fees(_ plan: AccountSetupPlan) throws -> CardBirthFees {
        guard let fees = plan.fees else { throw FeeAccountError.needsPasskey }
        return fees
    }

    func pocketOwner(_ pocket: String) async throws -> String {
        let client = client
        return try await PocketClient(client: client).owner(of: pocket, source: try config.readAccount())
    }

    func latestLedger() async throws -> UInt32 {
        try await client.latestLedger()
    }

    func linkCard(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws -> String {
        try await CardMembershipClient(client: client, config: config).submitLink(
            plan.setOwner, pocket: plan.pocket, account: plan.account, curve: plan.card.curve,
            signed: signed, feeSigner: try Self.fees(plan).fee
        )
    }

    func setManualPolicy(_ plan: AccountSetupPlan, signed: ChipSignedDigest?) async throws {
        try await CardMembershipClient(client: client, config: config).submitPolicy(
            plan.policy.flatMap { declared in signed.map { (declared, $0) } }, pocket: plan.pocket, curve: plan.card.curve, feeSigner: try Self.fees(plan).fee
        )
    }

    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool {
        let client = client
        return try await ChimpAccountClient(client: client, config: config)
            .hasCard(account: account, publicKey: publicKey, source: try config.readAccount())
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Fausse chaîne pour le simulateur et le catalogue : chaque étape attend un peu, rien ne part.
final class MockAccountCreationChain: AccountCreationChain, @unchecked Sendable {
    enum Scenario: String, CaseIterable, Identifiable {
        case success
        case networkErrorWhileLinking
        case feeAccountEmpty
        case notConfirmed
        case signatureExpired
        var id: String { rawValue }
    }

    var scenario: Scenario
    var delay: Duration
    private(set) var deployed = false
    /// Compte vers lequel la fausse Pocket pointe une fois liée.
    private(set) var linkedAccount: String?
    private var failuresLeft = 1

    init(scenario: Scenario = .success, delay: Duration = .milliseconds(900)) {
        self.scenario = scenario
        self.delay = delay
    }

    func verifyPossession(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws {
        try await Task.sleep(for: delay)
    }

    func isDeployed(_ account: String) async throws -> Bool { deployed }

    func deployAccount(_ plan: AccountSetupPlan) async throws -> String {
        try await Task.sleep(for: delay)
        if scenario == .feeAccountEmpty, failuresLeft > 0 {
            failuresLeft -= 1
            throw FeeAccountError.notFunded("GCCEZQBG5KTHWXPU3FJWHWISNIUHENXKXZKY4QMVA4BL3ZRLGIBPLRFY")
        }
        deployed = true
        return String(repeating: "a", count: 64)
    }

    func pocketOwner(_ pocket: String) async throws -> String {
        linkedAccount ?? pocket
    }

    func latestLedger() async throws -> UInt32 {
        scenario == .signatureExpired ? 2_000 : 900
    }

    func linkCard(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws -> String {
        try await Task.sleep(for: delay)
        if scenario == .networkErrorWhileLinking, failuresLeft > 0 {
            failuresLeft -= 1
            throw StellarError.rpc("The request timed out.")
        }
        if scenario == .notConfirmed, failuresLeft > 0 {
            failuresLeft -= 1
            linkedAccount = plan.account
            throw StellarError.notConfirmed(hash: String(repeating: "b", count: 64))
        }
        linkedAccount = plan.account
        return String(repeating: "b", count: 64)
    }

    func setManualPolicy(_ plan: AccountSetupPlan, signed: ChipSignedDigest?) async throws {
        try await Task.sleep(for: delay)
    }

    /// Comme sur la chaîne : le déploiement d'une naissance par carte liste déjà la carte.
    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool { deployed }
}
#endif
