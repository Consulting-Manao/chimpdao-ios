import Foundation
import Testing
@testable import ChimpDAO

/// Configuration par build : testnet par défaut avec `CHIMP_TESTNET`, mainnet sinon ; le choix de Réglages › Network
/// l'emporte.
struct NetworkConfigTests {
    @Test("La configuration de ce build : testnet avec CHIMP_TESTNET, mainnet sinon ; jamais de robinet sur le mainnet")
    func thisBuild() throws {
        #if CHIMP_TESTNET
        // « Add money » sur le testnet dans toutes les apps (2026-12-14) ; jamais sur le mainnet.
        #expect(ChimpNetworkConfig.forThisBuild() == .testnet)
        #expect(ChimpNetworkConfig.forThisBuild().features.addMoney)
        #else
        #expect(ChimpNetworkConfig.forThisBuild().network == .mainnet)
        #endif
        let mainnet = ChimpNetworkConfig.mainnet
        #expect(mainnet.endpoints.friendbot == nil && mainnet.usdcFaucet == nil && !mainnet.features.addMoney, "Ni friendbot ni robinet sur le mainnet")
    }

    /// Les enregistrements de `chimpdao-contracts` (`.config/stellar/`, écrits par son Makefile à chaque déploiement et
    /// épinglage), à côté de ce dépôt.
    nonisolated static let records = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "chimpdao-contracts/.config/stellar")

    /// Rien d'autre ne garde les deux dépôts d'accord. Un écart sur le code publié ferait proposer une mise à jour vers une
    /// tête dépassée, ou refuser toute naissance de compte ; sur une adresse, signer contre un contrat périmé. Le remède :
    /// `scripts/sync-published-code.sh` pour le code, `ChimpNetworkConfig` pour les adresses. Sauté sans le dépôt des
    /// contrats à côté.
    @Test(
        "Code publié et adresses des contrats : égaux aux enregistrements de chimpdao-contracts, sur chaque réseau",
        .enabled(if: FileManager.default.fileExists(atPath: NetworkConfigTests.records.path))
    )
    func agreesWithTheContractsRecords() throws {
        func record(_ name: String) throws -> String {
            try String(contentsOf: Self.records.appending(path: name), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for (network, config) in [("testnet", ChimpNetworkConfig.testnet), ("mainnet", .mainnet)] {
            for (kind, code) in [("pocket", config.contracts.pocketCode), ("account", config.contracts.accountCode)] {
                let head = try record("\(kind)_wasm_hash_\(network)")
                let history = try record("\(kind)_wasm_history_\(network)").split(separator: "\n").map(String.init)
                #expect(code == PublishedCode(head: head, history: history), "\(network) \(kind)")
            }
            let addresses = [
                (config.contracts.factory, "pocket_factory_\(network)_id"), (config.contracts.collection, "collection_\(network)_id"),
                (config.contracts.nfcNft, "nfc_nft_og_\(network)_id"), (config.contracts.router, "router_\(network)_id"),
            ]
            for (address, file) in addresses {
                #expect(address == (try record(file)), "\(file)")
            }
        }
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
        #expect(ReceiptAgain.seePosition(PositionLink(drawerAddress: "C", place: "V", assetCode: "XLM")).isOffered(.all))
        #expect(!ReceiptAgain.seePosition(PositionLink(drawerAddress: "C", place: "V", assetCode: "XLM")).isOffered(.none))
        let payAgain = ReceiptAgain.payAgain(SendPrefill(address: MockSendService.mayaAddress, asset: .xlm, amount: 1))
        #expect(payAgain.isOffered(.none), "Envoyer existe sur tous les réseaux")
    }
}
