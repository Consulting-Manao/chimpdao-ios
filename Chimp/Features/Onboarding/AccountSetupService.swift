import Foundation
import stellarsdk

/// Ce que la carte signera au tap d'A6, préparé **avant** d'ouvrir la session NFC (règles 8 et 9) :
/// la preuve de possession et `set_owner` vers le Main account à créer.
struct AccountSetupPlan {
    let card: ChipKeyInfo
    /// Wallet de la carte (Pocket), qui autorise `set_owner`.
    let pocket: String
    /// Campagne `nfc-nft` qui connaît la carte (preuve de possession Infineon par `verify_for_card`).
    let nftContract: String?
    /// Sel et adresse du Main account à créer.
    let accountSalt: Data
    let account: String
    /// La passkey qui naît avec la carte, et le compte de frais qu'elle déverrouille : il déploie et paie. `nil` dans
    /// la seule répétition à blanc, qui ne paie rien.
    var fees: CardBirthFees?
    /// Défi aléatoire de la preuve de possession.
    let challenge: Data
    /// Entrée `set_owner` déclarée (ordre 1), et son digest.
    let setOwner: DeclaredAuthorization
    /// Entrée `set_upgrade_policy(Manual)`, seulement si la Pocket est encore `Managed` : signée au même tap.
    var policy: DeclaredAuthorization?

    /// Dans l'ordre du tap : preuve de possession, `set_owner`, puis la politique s'il y en a une.
    var digests: [Data] { [challenge, setOwner.digest] + (policy.map { [$0.digest] } ?? []) }
}

#if CHIMP_ADMIN
/// Résultat de la répétition à blanc : tout ce qui a été vérifié, sans rien envoyer.
struct RehearsalReport: Equatable {
    let account: String
    let accountAlreadyDeployed: Bool
    /// Frais simulés du déploiement (stroops), `nil` si le compte existe déjà.
    let deploymentFee: UInt32?
    /// `recovery_id` de la preuve de possession (Infineon) ; `nil` pour une DUOX (vérification locale).
    let possessionRecoveryID: UInt32?
    /// `recovery_id` accepté pour `set_owner` (Infineon) ; `nil` pour une DUOX.
    let setOwnerRecoveryID: UInt32?
    /// Frais simulés de `set_owner` après `refitAuth` (stroops).
    let setOwnerFee: UInt32
    /// Texte exact d'un refus de signature par la Pocket, s'il a été observé.
    let rejectionSamples: [String]
    /// Frais simulés de `set_upgrade_policy(Manual)` ; `nil` si la Pocket n'est pas `Managed` (rien à changer).
    var policyFee: UInt32?
}

/// Répétition à blanc (Debug et Testing seulement, décision du 2026-09-29) : après le tap, vérifie la preuve de
/// possession, simule le déploiement et `set_owner`. **N'envoie rien** : jamais `sendTransaction`.
protocol AccountRehearsing {
    func rehearse(_ plan: AccountSetupPlan, signatures: [ChipSignedDigest]) async throws -> RehearsalReport
}
#endif

/// Préparation de la création du compte, **avant** le tap (règles 8 et 9). Lectures seulement.
/// Implémenté par `ChainAccountSetupService` et `MockAccountSetupService`.
protocol AccountSetupService {
    /// Dernier ledger, adresse du compte, entrée `set_owner` déclarée, défi.
    func prepare(card: ChipKeyInfo, pocket: String, accountSalt: Data, fees: CardBirthFees?) async throws -> AccountSetupPlan
}

/// Ce qu'une naissance avec carte reçoit de sa passkey : la passkey, au constructeur avec la carte, et son compte de
/// frais, financé, qui déploie le compte (l'adresse en dépend) et paie chaque envoi.
struct CardBirthFees {
    let passkey: PasskeySigner
    let fee: FeeAccount
}

enum AccountSetupError: Error, Equatable, LocalizedError {
    /// La carte n'a pas rendu autant de signatures que de digests.
    case missingSignatures(Int)

    var errorDescription: String? {
        switch self {
        case .missingSignatures(let count): "The card returned \(count) signature(s) instead of 2."
        }
    }
}

struct ChainAccountSetupService: AccountSetupService {
    let config: ChimpNetworkConfig

    func prepare(card: ChipKeyInfo, pocket: String, accountSalt: Data, fees: CardBirthFees?) async throws -> AccountSetupPlan {
        let client = SorobanClient(config: config)
        let resolver = ChainCardResolver(config: config)
        let state = try await resolver.state(of: card.publicKey)
        let account = try ChimpAccountClient(client: client, config: config)
            .predictedAddress(salt: accountSalt, deployer: fees?.fee.address ?? config.legacyDeployer)
        let ledger = try await client.latestLedger()
        let setOwner = try PocketClient.declareSetOwner(
            pocket: pocket, newOwner: account, passphrase: config.passphrase,
            currentLedger: ledger, nonce: try SorobanAuth.randomNonce()
        )
        let policy = try await CardMembershipClient(client: client, config: config).declarePolicy(pocket: pocket)
        return AccountSetupPlan(
            card: card, pocket: pocket, nftContract: state.nftContract, accountSalt: accountSalt,
            account: account, fees: fees, challenge: try CardPossession.challenge(), setOwner: setOwner, policy: policy
        )
    }

    static func details(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}

#if CHIMP_ADMIN
extension ChainAccountSetupService: AccountRehearsing {
    func rehearse(_ plan: AccountSetupPlan, signatures: [ChipSignedDigest]) async throws -> RehearsalReport {
        guard signatures.count == plan.digests.count else { throw AccountSetupError.missingSignatures(signatures.count) }
        let client = SorobanClient(config: config)
        let source = try config.readAccount()

        // 1. Preuve de possession, avant tout ce qui coûterait au payeur de frais.
        let nfcNft = NfcNftClient(client: client, defaultContract: config.contracts.nfcNft, collection: config.contracts.collection)
        let possessionID = try await CardPossession.verify(
            card: plan.card, challenge: plan.challenge, signed: signatures[0],
            nfcNft: nfcNft, nftContract: plan.nftContract, source: source
        )

        // 2. Déploiement du Main account : simulé seulement.
        let accounts = ChimpAccountClient(client: client, config: config)
        let deployed = try await client.isDeployed(plan.account)
        let deploymentFee: UInt32?
        if deployed {
            deploymentFee = nil
        } else {
            let fleet = try await FleetClient.readFleet(
                ChainFleetReader(reader: SimulationReader(client: client, source: config.legacyDeployer), factory: config.contracts.factory)
            )
            let operation = try ChimpAccountClient.deployOperation(
                wasmHash: try PasskeyAccountBirth.birthWasmHash(fleet: fleet), deployer: config.legacyDeployer, card: plan.card,
                passkeys: [], factory: config.contracts.factory, salt: plan.accountSalt
            )
            let transaction = try client.singleOperation(source: try config.readAccount(), operation: operation)
            try client.assemble(transaction, with: try await client.simulate(transaction))
            deploymentFee = transaction.fee
        }

        // 3. set_owner : simulation avec recherche du recovery_id, puis refitAuth (une simulation de plus).
        var rejections: [String] = []
        let pocketClient = PocketClient(client: client)
        let prepared = try await pocketClient.prepareSigned(
            declared: plan.setOwner, pocket: plan.pocket, function: "set_owner",
            arguments: try PocketClient.setOwnerArguments(newOwner: plan.account), curve: plan.card.curve,
            signed: signatures[1], source: try config.readAccount(),
            onRejected: { id, error in rejections.append("recovery_id \(id): \(Self.details(error))") }
        )
        try await client.refit(prepared.transaction)

        // 4. Diagnostic : si le premier recovery_id était le bon, on provoque un refus pour lire son texte exact.
        if rejections.isEmpty, let found = prepared.recoveryID, case .secp256k1(let signature) = signatures[1] {
            let wrong = (found + 1) % 4
            let error = try await pocketClient.setOwnerSimulationError(
                declared: plan.setOwner, pocket: plan.pocket, newOwner: plan.account,
                signature: signature, recoveryID: wrong, source: try config.readAccount()
            )
            rejections.append("recovery_id \(wrong): \(error.map(Self.details) ?? "accepted too (unexpected)")")
        }

        // 5. La politique `Manual`, si la Pocket est `Managed` : même simulation, rien d'envoyé.
        var policyFee: UInt32?
        if let policy = plan.policy {
            let signedPolicy = try await pocketClient.prepareSigned(
                declared: policy, pocket: plan.pocket, function: "set_upgrade_policy", arguments: CardMembershipClient.manualPolicyArguments,
                curve: plan.card.curve, signed: signatures[2], source: try config.readAccount()
            )
            policyFee = signedPolicy.transaction.fee
        }

        return RehearsalReport(
            account: plan.account, accountAlreadyDeployed: deployed, deploymentFee: deploymentFee,
            possessionRecoveryID: possessionID, setOwnerRecoveryID: prepared.recoveryID,
            setOwnerFee: prepared.transaction.fee, rejectionSamples: rejections, policyFee: policyFee
        )
    }
}
#endif

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Faux service pour le simulateur, le catalogue et les tests : aucune requête réseau.
final class MockAccountSetupService: AccountSetupService, @unchecked Sendable {
    enum Scenario: String, CaseIterable, Identifiable {
        case success
        case networkError
        case signatureRejected
        var id: String { rawValue }
    }

    var scenario: Scenario
    var delay: Duration
    private(set) var prepareCount = 0
    #if CHIMP_ADMIN
    private(set) var rehearseCount = 0
    #endif
    /// Dernier plan préparé (tests).
    private(set) var lastPlan: AccountSetupPlan?

    init(scenario: Scenario = .success, delay: Duration = .milliseconds(900)) {
        self.scenario = scenario
        self.delay = delay
    }

    func prepare(card: ChipKeyInfo, pocket: String, accountSalt: Data, fees: CardBirthFees?) async throws -> AccountSetupPlan {
        prepareCount += 1
        try await Task.sleep(for: delay)
        let account = try ChimpAccountClient.predictedAddress(
            deployer: fees?.fee.address ?? ChimpNetworkConfig.testnet.legacyDeployer, salt: accountSalt, network: .testnet
        )
        let setOwner = try PocketClient.declareSetOwner(
            pocket: pocket, newOwner: account, passphrase: ChimpNetworkConfig.testnet.passphrase, currentLedger: 1_000, nonce: 42
        )
        let plan = AccountSetupPlan(
            card: card, pocket: pocket, nftContract: ChimpNetworkConfig.testnet.contracts.nfcNft, accountSalt: accountSalt,
            account: account, fees: fees, challenge: Data(repeating: 0x5A, count: 32), setOwner: setOwner
        )
        lastPlan = plan
        return plan
    }

    #if CHIMP_ADMIN
    func rehearse(_ plan: AccountSetupPlan, signatures: [ChipSignedDigest]) async throws -> RehearsalReport {
        rehearseCount += 1
        try await Task.sleep(for: delay)
        switch scenario {
        case .success:
            return RehearsalReport(
                account: plan.account, accountAlreadyDeployed: false, deploymentFee: 29_353_225,
                possessionRecoveryID: plan.card.curve == .secp256k1 ? 1 : nil,
                setOwnerRecoveryID: plan.card.curve == .secp256k1 ? 0 : nil,
                setOwnerFee: 180_000, rejectionSamples: ["recovery_id 1: Simulation failed: HostError: Error(Contract, #201)"]
            )
        case .networkError:
            throw StellarError.rpc("The request timed out.")
        case .signatureRejected:
            throw StellarError.signatureRejected("Simulation failed: HostError: Error(Contract, #201)")
        }
    }
    #endif
}
#endif

#if CHIMP_ADMIN
#if DESIGN_CATALOG || CHIMP_MOCKS
extension MockAccountSetupService: AccountRehearsing {}
#endif
#endif
