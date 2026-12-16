import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Reprise de la création d'un compte, et la preuve de possession qui bloquait les reprises.
///
/// Cas réel du mainnet, constaté le 2026-12-11 : le compte `CC5LYUZ5…` était **fini** sur la chaîne (déployé, tiroir
/// relié, carte listée), mais chaque nouvel essai mourait à l'étape 1 sur `Error(Auth, InvalidAction)` — la seule
/// étape sans garde d'état de chaîne. Un compte complet restait inaccessible pour toujours.
struct CreationResumeTests {
    private let k1Key = MockChipReader.secp256k1Key
    private let pocket = "CALWOI2Z6NZ5ULEYRXZZTN7M35CMWMS6YJXTQTVPIOQXKEKWKTVELEMX"

    private func plan() throws -> AccountSetupPlan {
        let account = try ChimpAccountClient.predictedAddress(deployer: ChimpNetworkConfig.testnet.legacyDeployer, publicKey: k1Key, network: .testnet)
        let setOwner = try PocketClient.declareSetOwner(
            pocket: pocket, newOwner: account, passphrase: ChimpNetworkConfig.testnet.passphrase, currentLedger: 880, nonce: 1
        )
        return AccountSetupPlan(
            card: ChipKeyInfo(kind: .infineon2Go, publicKey: k1Key, pinActive: false), pocket: pocket,
            nftContract: ChimpNetworkConfig.testnet.contracts.nfcNft, accountSalt: ChimpAccountClient.salt(for: k1Key),
            account: account, challenge: Data(repeating: 0x5A, count: 32), setOwner: setOwner
        )
    }

    private func signatures() -> [ChipSignedDigest] {
        [.secp256k1(signature: Data(repeating: 0x11, count: 64)), .secp256k1(signature: Data(repeating: 0x22, count: 64))]
    }

    private func run(_ chain: ResumeChain) async throws -> (CreationResult, [CreationStep]) {
        let plan = try plan()
        var steps: [CreationStep] = []
        let result = try await AccountCreator(chain: chain).create(plan, signatures: signatures()) { steps.append($0) }
        return (result, steps)
    }

    // MARK: Le cas du mainnet

    /// La régression. La possession échoue comme sur le mainnet, mais tout est déjà fait : elle n'est pas appelée,
    /// et le compte s'ouvre.
    @Test("Tout est déjà fait : la possession n'est même pas demandée, malgré une erreur qui la ferait échouer")
    func anAlreadyFinishedAccountOpensDespiteABrokenPossessionCheck() async throws {
        let chain = ResumeChain(deployed: true, linked: true, hasTheCard: true)
        chain.possessionError = StellarError.simulationFailed("HostError: Error(Auth, InvalidAction)")

        let (result, steps) = try await run(chain)

        #expect(chain.calls == [], "Aucun appel qui coûte, et surtout aucune possession")
        #expect(result.account.hasPrefix("C"))
        #expect(result.deploymentHash == nil, "Rien n'a été déployé")
        #expect(result.linkHash == nil, "Rien n'a été relié")
        #expect(steps == [.checkingCard, .creatingAccount, .linkingCard, .confirming], "Les quatre étapes sont rapportées dans l'ordre")
    }

    /// Contre-épreuve de la règle : la possession ne se saute **que** si les deux envois se sautent.
    @Test("Tout est déjà fait : sans l'erreur, le résultat est le même", arguments: [true, false])
    func theSameRunWithoutTheError(withError: Bool) async throws {
        let chain = ResumeChain(deployed: true, linked: true, hasTheCard: true)
        if withError { chain.possessionError = StellarError.simulationFailed("Error(Auth, InvalidAction)") }
        let (result, _) = try await run(chain)
        #expect(result.deploymentHash == nil && result.linkHash == nil)
        #expect(!chain.calls.contains("possession"))
    }

    // MARK: Les cas où elle reste exigée

    @Test("Rien de fait : la possession est vérifiée d'abord, puis le déploiement et le lien")
    func afreshRunStillChecksPossessionFirst() async throws {
        let chain = ResumeChain(deployed: false, linked: false, hasTheCard: true)
        let (result, _) = try await run(chain)
        #expect(chain.calls == ["possession", "deploy", "policy", "link"], "La possession avant tout ce qui coûte, Manual avant le lien")
        #expect(result.deploymentHash == "deploy-hash")
        #expect(result.linkHash == "link-hash")
    }

    @Test("Déployé mais pas relié : un envoi reste à payer, donc la possession est exigée")
    func aHalfDoneRunStillChecksPossession() async throws {
        let chain = ResumeChain(deployed: true, linked: false, hasTheCard: true)
        let (result, _) = try await run(chain)
        #expect(chain.calls == ["possession", "policy", "link"], "Manual est réappliqué à chaque essai")
        #expect(result.deploymentHash == nil, "Le déploiement est sauté")
        #expect(result.linkHash == "link-hash")
    }

    @Test("Relié mais pas déployé : la possession est exigée aussi")
    func linkedButNotDeployedStillChecksPossession() async throws {
        let chain = ResumeChain(deployed: false, linked: true, hasTheCard: true)
        let (result, _) = try await run(chain)
        #expect(chain.calls == ["possession", "deploy"])
        #expect(result.linkHash == nil)
    }

    /// CLIENT-INTEGRATION §6.9 : une carte n'est jamais liée en suivant la flotte sans l'avoir choisi.
    @Test("Manual échoue : la carte n'est pas liée")
    func aFailedManualStopsTheLink() async {
        let chain = ResumeChain(deployed: false, linked: false, hasTheCard: true)
        chain.policyError = StellarError.simulationFailed("Error(Contract, #1)")
        await #expect(throws: StellarError.simulationFailed("Error(Contract, #1)")) { _ = try await run(chain) }
        #expect(chain.calls == ["possession", "deploy", "policy"], "Pas de set_owner")
    }

    /// Et quand un envoi reste à faire, une possession cassée bloque toujours — c'est son travail.
    @Test("Un envoi reste à faire et la possession échoue : rien n'est envoyé")
    func abrokenPossessionStillStopsARunThatWouldSpend() async throws {
        let chain = ResumeChain(deployed: false, linked: false, hasTheCard: true)
        chain.possessionError = StellarError.simulationFailed("Error(Auth, InvalidAction)")
        await #expect(throws: StellarError.simulationFailed("Error(Auth, InvalidAction)")) { _ = try await run(chain) }
        #expect(chain.calls == ["possession"], "Ni déploiement ni lien")
    }

    // MARK: Ce que sauter la possession ne permet pas

    /// Le garde-fou qui reste : l'étape 4 exige que le compte liste **cette** carte. Sauter la possession n'ouvre
    /// donc pas le compte d'un autre — et `plan.account` est de toute façon dérivée du sel et du payeur.
    @Test("Tout est « fait » mais le compte ne liste pas cette carte : refusé à la confirmation")
    func anAccountThatDoesNotListTheCardIsStillRefused() async {
        let chain = ResumeChain(deployed: true, linked: true, hasTheCard: false)
        chain.possessionError = StellarError.simulationFailed("Error(Auth, InvalidAction)")
        await #expect(throws: AccountCreationError.notConfirmedOnChain("the account doesn't list the card yet")) {
            _ = try await run(chain)
        }
    }

    /// Une naissance par passkey a déjà pris ce sel : son compte ne liste pas la carte. Rien n'est envoyé.
    @Test("L'adresse porte déjà un compte qui ne liste pas cette carte : refusé avant le Manual et le lien")
    func anAddressTakenByAnotherBirthIsRefusedBeforeLinking() async {
        let chain = ResumeChain(deployed: true, linked: false, hasTheCard: false)
        await #expect(throws: AccountCreationError.self) { _ = try await run(chain) }
        #expect(!chain.calls.contains("link"))
    }

    @Test("Le tiroir ne pointe pas vers le compte après l'envoi : refusé à la confirmation")
    func alinkThatNeverLandsIsRefused() async {
        let chain = ResumeChain(deployed: false, linked: false, hasTheCard: true, linkLands: false)
        await #expect(throws: AccountCreationError.notConfirmedOnChain("the card doesn't point to the account yet")) {
            _ = try await run(chain)
        }
    }

    // MARK: Le reste de la conduite

    @Test("Deux signatures sont exigées")
    func twoSignaturesAreRequired() async {
        let chain = ResumeChain(deployed: true, linked: true, hasTheCard: true)
        let plan = try! plan()
        await #expect(throws: AccountSetupError.missingSignatures(1)) {
            _ = try await AccountCreator(chain: chain).create(plan, signatures: [signatures()[0]]) { _ in }
        }
        #expect(chain.calls.isEmpty)
    }

    /// Un compte fini n'a plus besoin de la signature `set_owner`, donc son expiration ne doit plus rien bloquer :
    /// c'était l'autre façon de rester coincé.
    @Test("Tout est déjà fait : une signature set_owner expirée ne bloque plus")
    func anExpiredLinkSignatureNoLongerBlocksAFinishedAccount() async throws {
        let chain = ResumeChain(deployed: true, linked: true, hasTheCard: true)
        chain.ledger = 10_000
        let (result, _) = try await run(chain)
        #expect(result.account.hasPrefix("C"))
        #expect(!chain.calls.contains("link"))
    }

    @Test("Un envoi reste à faire et la signature a expiré : nouveau tap demandé")
    func anExpiredLinkSignatureStillStopsAnUnfinishedRun() async {
        let chain = ResumeChain(deployed: true, linked: false, hasTheCard: true)
        chain.ledger = 10_000
        await #expect(throws: AccountCreationError.signatureExpired) { _ = try await run(chain) }
        #expect(!chain.calls.contains("link"))
    }
}

/// Fausse chaîne pour les reprises : état de départ réglable (déployé, relié, carte listée), possession qui peut
/// échouer, et la liste des appels qui coûtent.
private final class ResumeChain: AccountCreationChain, @unchecked Sendable {
    var deployed: Bool
    var linkedAccount: String?
    var hasTheCard: Bool
    var ledger: UInt32 = 900
    var possessionError: Error?
    var policyError: Error?
    let linkLands: Bool
    private(set) var calls: [String] = []
    private let account: String

    init(deployed: Bool, linked: Bool, hasTheCard: Bool, linkLands: Bool = true) {
        account = try! ChimpAccountClient.predictedAddress(
            deployer: ChimpNetworkConfig.testnet.legacyDeployer, publicKey: MockChipReader.secp256k1Key, network: .testnet
        )
        self.deployed = deployed
        self.hasTheCard = hasTheCard
        self.linkLands = linkLands
        linkedAccount = linked ? account : nil
    }

    func verifyPossession(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws {
        calls.append("possession")
        if let possessionError { throw possessionError }
    }

    func isDeployed(_ account: String) async throws -> Bool { deployed }

    func deployAccount(_ plan: AccountSetupPlan) async throws -> String {
        calls.append("deploy")
        deployed = true
        return "deploy-hash"
    }

    /// Un tiroir qui n'a pas de propriétaire se possède lui-même, comme après l'enregistrement.
    func pocketOwner(_ pocket: String) async throws -> String { linkedAccount ?? pocket }

    func latestLedger() async throws -> UInt32 { ledger }

    func linkCard(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws -> String {
        calls.append("link")
        if linkLands { linkedAccount = plan.account }
        return "link-hash"
    }

    func setManualPolicy(_ plan: AccountSetupPlan, signed: ChipSignedDigest?) async throws {
        calls.append("policy")
        if let policyError { throw policyError }
    }

    /// Comme sur la chaîne : le déploiement d'une naissance par carte liste déjà la carte.
    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool {
        hasTheCard && deployed && account == self.account
    }
}
