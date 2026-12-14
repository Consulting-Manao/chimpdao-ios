import Foundation
import Testing
@testable import ChimpDAO

/// Configuration par build (décisions de Barth du 2026-10-19 et du 2026-10-23) : tous les builds sur le testnet, la Release
/// (ChimpDAO 2.0.0, app publique) comme Chimp Test ; le mainnet prêt pour plus tard ; passée
/// partout depuis la session, sans valeur par défaut ; mainnet incomplet → l'app ne démarre pas, jamais de repli.
struct NetworkConfigTests {
    @Test("La configuration de ce build : testnet en Debug et Testing ; mainnet en Release, refusé tant qu'il est incomplet")
    func thisBuild() throws {
        #if CHIMP_TESTNET_STORE
        // Chimp Test (App Store) : le testnet, sans « Add money from another chain ».
        var store = ChimpNetworkConfig.testnet
        store.features.addMoney = false
        #expect(try ChimpNetworkConfig.forThisBuild() == store)
        #elseif CHIMP_TESTNET
        #expect(try ChimpNetworkConfig.forThisBuild() == .testnet)
        #expect(try ChimpNetworkConfig.forThisBuild().features.addMoney, "Chimp Dev garde « Add money »")
        #else
        // Un build mainnet (sans CHIMP_TESTNET) : jamais de repli sur le testnet, et depuis le
        // 2026-12-07 la configuration est complète, donc il démarre.
        #expect(try ChimpNetworkConfig.forThisBuild().network == .mainnet)
        #endif
    }

    @Test("Mainnet : plus rien ne manque, il se résout (valeurs du 2026-12-07)")
    func mainnetIsComplete() throws {
        let draft = ChimpNetworkConfig.mainnetDraft
        #expect(draft.missing.isEmpty, "Il manque : \(draft.missing)")
        let config = try draft.complete()
        #expect(config.network == .mainnet)
        #expect(config.passphrase == "Public Global Stellar Network ; September 2015")
    }

    /// Ces valeurs engagent de l'argent **réel**. Le test les épingle pour qu'une modification soit un
    /// geste conscient et non un accident : elles viennent de
    /// `reference/chimp-contracts/.config/stellar/*_mainnet*` et de `docs/MAINNET-MIGRATION.md`.
    @Test("Mainnet : les contrats migrés, le Worker partagé et le payeur de frais")
    func mainnetValues() throws {
        let config = try ChimpNetworkConfig.mainnetDraft.complete()
        #expect(config.contracts.factory == "CDD4EK5ILEECEZKTON3PC5YWQFMFODMG4X27TTNIZ7WQT3KUR5C7DWYU")
        #expect(config.contracts.collection == "CCWQBP7UOTSHMNEVE2P2DCLNI37CFA4WNPMUBNES5BH7QEEEUBXL7Y5Z")
        #expect(config.contracts.nfcNft == "CD6TCEK4DUGLZJ77YGOIVLNHTQ2HDVBULNAX7MOKPMHCPB6LKSDNMEWA")
        #expect(config.contracts.accountWasmHash == "51ab668924feb73e1c875cc769f293a8573d9126fa050d4ad4bcee7f7fdf90ce")
        #expect(config.contracts.router == "CAQZ4SWXVCSWMXP42TGMAFVMOPWSIBI27AUL3VHEOOEIEW6L4RXX2Y7W")
        #expect(config.contracts.admin == "GAEUFBE244A4MFUCMGUPMHJ26MPHMDJSY4XX3UMKNVT4QTLSQHDPTN23")
        #expect(config.feePayer == "GATMYDU4FEPGJUGFPAE4ADAWZPDUVLNSIX5A2QJ2JC67BNQV5LPGPCLW")
        #expect(config.endpoints.rpc.absoluteString == "https://rpc.lightsail.network")
        // Le même Worker que le testnet : c'est le champ `network` de la requête qui choisit le réseau.
        #expect(config.feeSignerURL == ChimpNetworkConfig.testnet.feeSignerURL)
        // Mais jamais le même payeur de frais.
        #expect(config.feePayer != ChimpNetworkConfig.testnet.feePayer)
    }

    @Test("Mainnet : aucun robinet ; la création sans carte suit la tête publiée par la factory")
    func mainnetHasNoFaucetAndPasskeysFollowTheFleet() throws {
        let config = try ChimpNetworkConfig.mainnetDraft.complete()
        #expect(config.endpoints.friendbot == nil && config.usdcFaucet == nil, "Ni friendbot ni robinet sur le mainnet")
        // `fleet()` de la factory mainnet, relu le 2026-12-14 : la tête du compte gère les passkeys, donc
        // tout compte naît dessus et le lien « I don't have a card yet » est montré.
        let mainnet = Fleet(
            epoch: 3,
            pocket: FleetTarget(
                head: "179618217c8207f5ea5c9d38fddb2223e0d754d93ae8ee24d74bcd86b058fbb7",
                history: ["30713fde5d918d02fbaf75cb05a72cc8f922704d73ea86333915c3ba8690fd5b", "179618217c8207f5ea5c9d38fddb2223e0d754d93ae8ee24d74bcd86b058fbb7"],
                legacy: false
            ),
            account: FleetTarget(
                head: "99e5e4a50921aaa13032e80b2089a0063dc83b0db56c89a8c566cf0f6d284aaa",
                history: [config.contracts.accountWasmHash, "99e5e4a50921aaa13032e80b2089a0063dc83b0db56c89a8c566cf0f6d284aaa"],
                legacy: false
            )
        )
        #expect(PasskeyAvailability.canCreate(fleet: mainnet))
        #expect(try PasskeyAccountBirth.birthWasmHash(fleet: mainnet) == "99e5e4a50921aaa13032e80b2089a0063dc83b0db56c89a8c566cf0f6d284aaa")
        // Une factory sans `fleet()` : repli sur le hash livré, d'avant les passkeys, et la naissance est refusée.
        let legacy = Fleet(
            epoch: nil,
            pocket: FleetTarget(head: nil, history: [], legacy: true),
            account: FleetTarget(head: config.contracts.accountWasmHash, history: [], legacy: true)
        )
        #expect(!PasskeyAvailability.canCreate(fleet: legacy))
    }

    /// Le même chemin que le mainnet, rempli avec les valeurs du testnet : il rend exactement `.testnet`.
    private func testnetDraft(factory: String? = ChimpNetworkConfig.testnet.contracts.factory) -> NetworkConfigDraft {
        let t = ChimpNetworkConfig.testnet
        return NetworkConfigDraft(
            network: t.network, passphrase: t.passphrase, rpc: t.endpoints.rpc, horizon: t.endpoints.horizon,
            explorer: t.endpoints.explorer, friendbot: t.endpoints.friendbot, factory: factory,
            collection: t.contracts.collection, nfcNft: t.contracts.nfcNft, accountWasmHash: t.contracts.accountWasmHash,
            router: t.contracts.router, admin: t.contracts.admin, feeSignerURL: t.feeSignerURL, feePayer: t.feePayer,
            usdcIssuer: t.usdcIssuer, usdcFaucet: t.usdcFaucet, ledgerAnchor: t.ledgerAnchor, features: t.features
        )
    }

    @Test("Une configuration complète est acceptée ; une valeur vide (\"\") compte comme absente")
    func complete() throws {
        #expect(try testnetDraft().complete() == .testnet)
        #expect(testnetDraft(factory: "").missing == ["contracts.factory"])
        #expect(throws: NetworkConfigError.self) { try testnetDraft(factory: "").complete() }
    }

    @Test("La session porte la configuration ; son réseau en découle")
    func session() {
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
        #expect(session.config == .testnet)
        #expect(session.network == .testnet)
    }

    /// Garde-fou de lecture du code : aucun réseau par défaut dans l'app (hors `Config/` et le mode admin, testnet par
    /// construction). Un paramètre `= .testnet` oublié ferait parler un service au testnet dans un build mainnet.
    @Test("Aucun « = .testnet » ni « ?? .testnet » dans le code de l'app")
    func noDefaultNetwork() throws {
        let patterns = [": ChimpNetworkConfig = ", ": StellarNetwork = ", "?? .testnet", "?? .mainnet"]
        var violations: [String] = []
        for (name, text) in try AsyncAmountRuleTests.sources() where !name.contains("/Config/") && !name.contains("/Admin/") {
            for (index, line) in text.components(separatedBy: "\n").enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for pattern in patterns where line.contains(pattern) {
                    violations.append("\(name):\(index + 1) \(pattern)")
                }
            }
        }
        #expect(violations.isEmpty, "\(violations)")
    }

    // MARK: Fonctions par réseau

    @Test("Testnet : tout est allumé ; mainnet : ce que demande la tranche 3, sans Add money ni DUOX")
    func features() {
        #expect(ChimpNetworkConfig.testnet.features == .all)
        #expect(ChimpNetworkConfig.mainnetDraft.features == NetworkFeatures(swap: true, grow: true, addMoney: false, cetes: true, duoxCards: false))
    }

    @Test("CETES éteint : ni configuration Etherfuse ni actif CETES, le reste des actifs inchangé")
    func cetesOff() throws {
        var config = ChimpNetworkConfig.testnet
        #expect(config.etherfuse != nil)
        #expect(try SACClient.stellarAssets(config: config).contains { $0.code == "CETES" })
        config.features.cetes = false
        #expect(config.etherfuse == nil)
        let codes = try SACClient.stellarAssets(config: config).map(\.code)
        #expect(!codes.contains("CETES"))
        #expect(codes.contains("XLM") && codes.contains("USDC"))
    }

    @Test("Reçus : « Swap again » et « See my position » seulement si Swap et Grow sont allumés")
    func receiptButtons() {
        let swapAgain = ReceiptAgain.swapAgain(SwapPrefill(drawerAddress: "C", given: .xlm, received: .usdc, amount: nil))
        #expect(swapAgain.isOffered(.all) && !swapAgain.isOffered(.none))
        #expect(ReceiptAgain.seePosition(drawerAddress: "C").isOffered(.all))
        #expect(!ReceiptAgain.seePosition(drawerAddress: "C").isOffered(.none))
        let payAgain = ReceiptAgain.payAgain(SendPrefill(address: MockSendService.mayaAddress, asset: .xlm, amount: 1, origin: .payAgain))
        #expect(payAgain.isOffered(.none), "Envoyer existe sur tous les réseaux")
    }

    // MARK: Pas de faux par défaut

    /// Garde-fou de lecture du code (décision de Barth du 2026-10-19) : aucun paramètre de l'app ne prend un service
    /// factice par défaut ; un service manquant doit être une erreur, jamais un faux envoi ou un faux reçu.
    @Test("Aucun paramètre « = Mock… » ni « = SendMockSettings.makeService() » dans le code de l'app")
    func noMockDefaults() throws {
        let pattern = try Regex(#"(:\s*\w+\??\s*=\s*Mock\w*\()|(=\s*SendMockSettings\.makeService\(\))"#)
        var violations: [String] = []
        for (name, text) in try AsyncAmountRuleTests.sources() where !name.contains("Catalog") && !name.contains("/Admin/") {
            for (index, line) in text.components(separatedBy: "\n").enumerated() where line.contains(pattern) {
                violations.append("\(name):\(index + 1)")
            }
        }
        #expect(violations.isEmpty, "\(violations)")
    }
}
