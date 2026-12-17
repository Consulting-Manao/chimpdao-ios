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
