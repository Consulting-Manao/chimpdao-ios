import Foundation
import Testing
@testable import ChimpDAO

/// Retours du call avec Pamphile (2026-10-01), thème 2 : code QR en C1 (adresse ou lien SEP-7), envois préremplis
/// (« Pay again », « Send back »), texte de partage de Recevoir.
struct ScanAndPrefillTests {
    private let rules = ScanRules(config: .testnet)
    private let maya = MockSendService.mayaAddress
    private let testnet = "network_passphrase=Test%20SDF%20Network%20%3B%20September%202015"

    // MARK: Code QR (les adresses seules passent par `StellarAddressParserTests`)

    @Test("SEP-7 pay : destination, montant, XLM par défaut, passphrase testnet décodée")
    func payLinkXLM() throws {
        let link = "web+stellar:pay?destination=\(maya)&amount=12.5&\(testnet)"
        #expect(try ScannedCodeParser.parse(link, rules: rules).get()
            == SendPrefill(address: maya, asset: .xlm, amount: Decimal(string: "12.5")!))
        // Schéma en majuscules, sans montant.
        let noAmount = try ScannedCodeParser.parse("WEB+STELLAR:pay?destination=\(maya)&\(testnet)", rules: rules).get()
        #expect(noAmount.amount == nil)
        #expect(noAmount.asset == .xlm)
    }

    @Test("SEP-7 pay : USDC de l'émetteur de Config, memo ID ; autre émetteur ou autre actif : refus")
    func payLinkUSDC() throws {
        let issuer = ChimpNetworkConfig.testnet.usdcIssuer
        let link = "web+stellar:pay?destination=\(maya)&amount=5&asset_code=USDC&asset_issuer=\(issuer)&memo=1234567890&memo_type=MEMO_ID&\(testnet)"
        #expect(try ScannedCodeParser.parse(link, rules: rules).get()
            == SendPrefill(address: maya, memoID: 1_234_567_890, asset: .usdc, amount: 5))
        let otherIssuer = "web+stellar:pay?destination=\(maya)&asset_code=USDC&asset_issuer=\(maya)&\(testnet)"
        #expect(ScannedCodeParser.parse(otherIssuer, rules: rules) == .failure(.unsupportedAsset("USDC")))
        let eurc = "web+stellar:pay?destination=\(maya)&asset_code=EURC&asset_issuer=\(issuer)&\(testnet)"
        #expect(ScannedCodeParser.parse(eurc, rules: rules) == .failure(.unsupportedAsset("EURC")))
    }

    @Test("SEP-7 : sans passphrase = réseau public (refusé sur testnet) ; tx, callback, memo texte : refus ; autre chose qu'un code de paiement : refus")
    func refusedLinks() {
        #expect(ScannedCodeParser.parse("web+stellar:pay?destination=\(maya)&amount=1", rules: rules) == .failure(.otherNetwork))
        let pubnet = "network_passphrase=Public%20Global%20Stellar%20Network%20%3B%20September%202015"
        #expect(ScannedCodeParser.parse("web+stellar:pay?destination=\(maya)&\(pubnet)", rules: rules) == .failure(.otherNetwork))
        #expect(ScannedCodeParser.parse("web+stellar:tx?xdr=AAAA&\(testnet)", rules: rules) == .failure(.signRequest))
        #expect(ScannedCodeParser.parse("web+stellar:pay?destination=\(maya)&callback=url%3Ahttps%3A%2F%2Fexample.com&\(testnet)", rules: rules) == .failure(.callback))
        #expect(ScannedCodeParser.parse("web+stellar:pay?destination=\(maya)&memo=hello&memo_type=MEMO_TEXT&\(testnet)", rules: rules) == .failure(.wordMemo))
        #expect(ScannedCodeParser.parse("web+stellar:pay?destination=\(maya)&memo=42&\(testnet)", rules: rules) == .failure(.wordMemo),
                "Sans memo_type, le memo est un texte : jamais deviné en memo ID")
        #expect(ScannedCodeParser.parse("web+stellar:pay?amount=1&\(testnet)", rules: rules) == .failure(.notAPaymentCode))
        #expect(ScannedCodeParser.parse("web+stellar:pay?destination=nope&\(testnet)", rules: rules) == .failure(.address(.notStellar)))
        #expect(ScannedCodeParser.parse("S" + String(repeating: "A", count: 55), rules: rules) == .failure(.address(.secretKey)),
                "Une clé secrète scannée est refusée, comme collée")
        #expect(ScannedCodeParser.parse("https://chimpdao.xyz", rules: rules) == .failure(.notAPaymentCode))
        #expect(ScannedCodeParser.parse("", rules: rules) == .failure(.notAPaymentCode))
    }

    // MARK: Envoyer prérempli

    @Test("Scan : code accepté → C1 rempli (memo ID compris) ; code refusé → message, adresse gardée, effacé si elle change")
    func scanInModel() {
        let model = SendFlowModel(service: MockSendService(delay: .zero), timing: .immediate)
        model.scanned(" \(maya)\n")
        #expect(model.scanIssue == nil)
        #expect(model.addressText == maya, "Le QR de Recevoir est une adresse seule")
        model.addressText = MockSendService.tomAddress
        model.isScannerPresented = true
        model.scanned("web+stellar:tx?xdr=AAAA&\(testnet)")
        #expect(!model.isScannerPresented)
        #expect(model.scanIssue == .signRequest)
        #expect(model.addressText == MockSendService.tomAddress)
        model.scanned("web+stellar:pay?destination=\(maya)&amount=3&memo=77&memo_type=MEMO_ID&\(testnet)")
        #expect(model.scanIssue == nil)
        #expect(model.addressText == maya)
        #expect(model.memoText == "77")
        #expect(model.asset == .xlm)
        #expect(model.amount.value == 3)
        model.scanned("nonsense")
        #expect(model.scanIssue == .notAPaymentCode)
        model.addressText = ""
        #expect(model.scanIssue == nil)
    }

    @Test("C9 « Pay again » : même adresse, même actif, même montant, jamais pour un Move ; « Send back » prévient tant que l'adresse n'a pas changé")
    func sendAgainAfterSent() async {
        let service = MockSendService(delay: .zero, nfcDelay: .zero)
        let model = SendFlowModel(service: service, timing: .immediate)
        model.pasteAddress(maya)
        await model.load()
        model.setAmount(25)
        model.continueToReview()
        model.confirmReview()
        await eventually { model.signingStage == .enteringPin }
        model.pinEntered("1234")
        await eventually { model.sendAgainPrefill != nil }
        let prefill = SendPrefill(address: maya, asset: .usdc, amount: 25)
        #expect(model.sendAgainPrefill == prefill)
        if case .finished(.sent(let receipt)) = model.signingStage {
            #expect(receipt.activityRecord.from == MockReceiveDataSource.mainAddress, "Reçu de C9 : parti de Main")
            #expect(receipt.activityRecord.to == maya)
        } else {
            Issue.record("Envoi non confirmé")
        }

        let again = SendFlowModel(service: MockSendService(delay: .zero), timing: .immediate)
        again.apply(prefill)
        #expect(again.addressText == maya)
        #expect(again.asset == .usdc)
        #expect(again.amount.value == 25)
        #expect(!again.isSendingBack)

        let tooPrecise = SendFlowModel(service: MockSendService(delay: .zero), timing: .immediate)
        tooPrecise.apply(SendPrefill(address: maya, asset: .usdc, amount: Decimal(string: "0.1234567")!))
        #expect(tooPrecise.asset == .usdc)
        #expect(tooPrecise.amount.isEmpty, "Jamais arrondi : à taper en C2")

        let back = SendFlowModel(service: MockSendService(delay: .zero), timing: .immediate)
        back.apply(SendPrefill(address: maya, asset: .usdc, amount: 25, isSendBack: true))
        #expect(back.isSendingBack)
        back.addressText = MockSendService.tomAddress
        #expect(!back.isSendingBack)

        let move = SendFlowModel(service: MockSendService(delay: .zero), kind: .move, timing: .immediate)
        #expect(move.sendAgainPrefill == nil)
    }

    // MARK: Partage de Recevoir

    @Test("Partage : adresse complète ; l'avertissement « ce réseau seulement » sur testnet, pas sur mainnet ; wallet d'une carte nommé")
    func shareText() {
        let address = MockReceiveDataSource.mainAddress
        let testnet = ReceiveViewModel.shareText(address: address, drawerTitle: nil, network: .testnet)
        #expect(testnet.contains(address))
        #expect(testnet.contains("⚠️"))
        let card = ReceiveViewModel.shareText(address: address, drawerTitle: "Jungle's wallet", network: .testnet)
        #expect(card.contains("Jungle's wallet") && card.contains(address))
        let mainnet = ReceiveViewModel.shareText(address: address, drawerTitle: nil, network: .mainnet)
        #expect(mainnet.contains(address))
        #expect(!mainnet.contains("⚠️"), "Pas d'avertissement de réseau de test sur mainnet")
    }
}
