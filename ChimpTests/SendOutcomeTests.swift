import Foundation
import Testing
@testable import ChimpDAO

/// Jalon 7, étape 2 : envoi après la signature et son issue (C9, non confirmé, attendre, rien n'est parti, impossible
/// à dire), paiement en attente gardé sur le téléphone, erreurs avant toute signature, tiroirs du vrai service.
struct SendOutcomeTests {
    /// Parcours prêt sur la vérification : 1 XLM pour Maya, depuis Main, ordre « PIN puis tap ».
    private func reviewReady(_ result: MockSendService.ResultScenario = .sent) async -> (SendFlowModel, MockSendService) {
        let service = MockSendService(resultScenario: result, delay: .zero, nfcDelay: .zero)
        service.authorizationWait = .milliseconds(500)
        let model = SendFlowModel(service: service, signingOrder: .pinThenTap, timing: .immediate)
        await model.loadIfNeeded()
        model.choose(SendContact(id: "maya", name: "Maya", color: .pink, address: MockSendService.mayaAddress))
        model.select(drawerID: "main")
        model.select(asset: .xlm)
        model.setAmount(1)
        model.continueToReview()
        return (model, service)
    }

    /// PIN puis tap, jusqu'au lancement du scan.
    private func signWithPIN(_ model: SendFlowModel) async {
        model.confirmReview()
        await eventually { model.stage == .enteringPin }
        model.pinEntered("1234")
        model.scanCard()
    }

    private func outcome(_ model: SendFlowModel) -> SigningOutcome<SendReceipt>? {
        if case .finished(let outcome) = model.stage { return outcome }
        return nil
    }

    // MARK: Issues

    @Test("Confirmé : C9 avec le reçu, un seul envoi, rien en attente sur le téléphone")
    func sent() async {
        let (model, service) = await reviewReady()
        await signWithPIN(model)
        await eventually { outcome(model) != nil }
        guard case .sent(let receipt) = outcome(model) else { Issue.record("expected sent"); return }
        #expect(receipt.summary.recipientName == "Maya")
        #expect(receipt.summary.amount == 1)
        #expect(receipt.summary.asset == .xlm)
        #expect(receipt.transactionHash == MockSendService.fakeHash)
        #expect(model.signed?.cardName == "Jungle")
        #expect(service.submitCount == 1)
        #expect(service.refreshCount == 1, "L'autorisation est revérifiée juste avant le tap")
        #expect(service.pendingSend == nil)
        #expect(model.isSigningLocked, "Pas de retour possible depuis C9, seulement ses boutons")
    }

    private func isWaiting(_ model: SendFlowModel) -> Bool {
        if case .waiting = outcome(model) { return true }
        return false
    }

    /// Revue de sécurité F7 : le paiement est gardé sur le téléphone dès le retour de la carte, **avant** l'envoi ; sinon,
    /// si iOS tue l'app pendant l'envoi, rien ne bloquerait une nouvelle signature.
    /// Revue de sécurité F3, partie 2 (décision de Pamphile du 2026-10-19) : un serveur (ou le RPC) garde l'autorisation
    /// signée et répond « échec ». Tant qu'elle n'a pas expiré, « Try again » la renvoie **telle quelle** : un seul nonce,
    /// donc une seule exécution possible. Une nouvelle signature ne vient qu'après « Nothing was sent », certain.
    @Test("Paiement signé : gardé avant l'envoi ; retenu, la même autorisation renvoyée (jamais après un redémarrage) ; refusé, « Nothing was sent » à l'expiration ; incertain ou pas confirmé, gardé jusqu'à « Check again »")
    func pendingPayment() async throws {
        let (model, service) = await reviewReady(.withheld)
        service.authorizationWait = .seconds(30)
        service.delay = .milliseconds(100)
        await signWithPIN(model)
        await eventually { if case .sending = model.stage { true } else { false } }
        #expect(service.pendingSend != nil, "Gardé avant l'envoi")
        await eventually { isWaiting(model) }
        #expect(!model.canTryAgain, "Pas de nouvelle signature tant que la première peut servir")
        #expect(model.canResend)

        let reopened = SendFlowModel(service: service, signingOrder: .pinThenTap, timing: .immediate)
        await reopened.loadIfNeeded()
        await eventually { isWaiting(reopened) }
        #expect(!reopened.canResend && !reopened.canTryAgain, "Après un redémarrage, la signature n'est plus là : on attend l'expiration")

        // Le renvoi échoue avant de sortir (compte de frais illisible) : la première autorisation peut encore servir,
        // donc jamais « Nothing was sent » ni une nouvelle signature ; l'attente reste.
        service.nextSubmitError = StellarError.rpc("fee account unreadable (mock)")
        model.resend()
        #expect(!model.canResend, "Un second tap ne renvoie rien")
        await eventually { isWaiting(model) }
        #expect(service.pendingSend != nil && !model.canTryAgain && model.canResend)

        model.resend()
        await eventually { service.submitted.count == 2 || service.prepareCount > 1 }
        #expect(service.signCount == 1, "Aucune nouvelle signature")
        #expect(service.prepareCount == 1, "Aucune nouvelle préparation (même nonce, même expiration)")
        #expect(service.submitted.count == 2 && service.submitted.last == service.submitted.first, "Exactement la même autorisation signée")
        await eventually { if case .sent = outcome(model) { true } else { false } }
        #expect(service.pendingSend == nil)

        let (refused, refusedService) = await reviewReady(.rejectedThenNothingSent)
        await signWithPIN(refused)
        await eventually { isWaiting(refused) }
        #expect(refusedService.pendingSend != nil, "Gardé sur le téléphone tant que l'autorisation peut servir")
        #expect(!refused.canTryAgain)
        refused.confirmReview()
        #expect(refusedService.prepareCount == 1, "Aucun renvoi pendant l'attente")
        await eventually { outcome(refused) == .nothingSent }
        #expect(refusedService.pendingSend == nil)
        #expect(refused.canTryAgain)
        refused.tryAgain()
        #expect(refused.stage == .idle)
        refused.confirmReview()
        await eventually { refusedService.prepareCount == 2 }

        let (unsure, unsureService) = await reviewReady(.undetermined)
        await signWithPIN(unsure)
        await eventually { outcome(unsure) == .undetermined }
        #expect(unsureService.pendingSend != nil)
        #expect(!unsure.canTryAgain, "Jamais « Send again » quand l'issue est incertaine")
        #expect(unsure.technicalDetails?.contains("no longer keeps") == true)
        unsure.checkAgain()
        await eventually { unsureService.checkCount == 2 }

        let (late, lateService) = await reviewReady(.notConfirmedThenSent)
        await signWithPIN(late)
        await eventually { outcome(late) == .notConfirmed }
        #expect(lateService.pendingSend?.trace.transactionHash == MockSendService.fakeHash)
        #expect(!late.canTryAgain)
        #expect(late.explorerURL != nil)
        late.checkAgain()
        await eventually { if case .sent = outcome(late) { true } else { false } }
        #expect(lateService.pendingSend == nil)
        #expect(lateService.submitCount == 1)
    }

    /// Revue de sécurité F-352b0d8dfb : le paiement signé partait même quand le téléphone n'avait pas pu le garder. L'app
    /// tuée pendant l'envoi laissait alors signer un second paiement pendant que le premier pouvait encore servir.
    @Test("Téléphone plein : un paiement signé que le téléphone n'a pas pu garder ne part pas ; « Nothing was sent » dit pourquoi, et on peut réessayer")
    func anUnsavedPaymentNeverLeaves() async {
        let (model, service) = await reviewReady()
        service.nextSaveError = CocoaError(.fileWriteOutOfSpace)
        await signWithPIN(model)
        await eventually { outcome(model) != nil }
        #expect(outcome(model) == .nothingSent)
        #expect(service.submitted.isEmpty, "Rien n'est parti")
        #expect(model.failureReason == .notSaved && !model.pendingSaveFailed)
        #expect(model.canTryAgain && service.pendingSend == nil)
    }

    @Test("Envoyer rouvert avec un paiement en attente : son état est vérifié, jamais un nouvel envoi ; le résumé relit le memo ID de l'adresse M")
    func resumePending() async {
        let service = MockSendService(resultScenario: .undetermined, delay: .zero, nfcDelay: .zero)
        service.pendingSend = PendingSend(
            trace: PaymentTrace(token: "t", from: "C", destination: MockSendService.mayaAddress, units: 1, nonce: 1, preparedAtLedger: 1, expirationLedger: 121),
            recipient: MockSendService.mayaAddress, recipientName: "Maya", drawerTitle: "Main account",
            asset: SendAsset.xlm.rawValue, amount: 1, signedAt: .now
        )
        let model = SendFlowModel(service: service, signingOrder: .pinThenTap, timing: .immediate)
        await model.loadIfNeeded()
        #expect(model.resumedPending)
        #expect(service.checkCount == 1)
        #expect(outcome(model) == .undetermined)
        #expect(model.summary?.recipientName == "Maya")
        #expect(model.draft == nil)
        #expect(!model.canTryAgain)

        let exchange = PendingSend(
            trace: PaymentTrace(token: "t", from: "C", destination: "M", units: 1, nonce: 1, preparedAtLedger: 1, expirationLedger: 2),
            recipient: MockSendService.exchangeMuxedAddress, recipientName: nil, drawerTitle: "Main account",
            asset: "usdc", amount: 25, signedAt: .now
        )
        let summary = SendSummary(exchange, network: .testnet)
        #expect(summary.memoID == 1_234_567_890)
        #expect(summary.asset == .usdc)
        #expect(summary.recipientLabel == StellarAddressParser.short(MockSendService.exchangeMuxedAddress))
    }

    // MARK: Erreurs avant toute signature

    @Test("Avant l'envoi, rien n'est parti : PIN faux (essais restants, PIN effacé), PIN bloqué, carte retirée (Chimpy)")
    func cardRefusals() async {
        let (model, service) = await reviewReady()
        service.nextSignError = ChipError.wrongPIN(retriesLeft: 2)
        await signWithPIN(model)
        await eventually { model.pinState == .wrong(triesLeft: 2) }
        #expect(model.stage == .enteringPin)
        #expect(model.pin.isEmpty)

        service.nextSignError = ChipError.pinLocked
        model.pinEntered("1234")
        model.scanCard()
        await eventually { model.pinState == .blocked }

        let (moved, movedService) = await reviewReady()
        movedService.nextSignError = ChipError.transport("Tag connection lost")
        await signWithPIN(moved)
        await eventually { moved.tapProblem != nil }
        #expect(moved.tapProblem == .card(.cardMoved))
        #expect(service.submitCount + movedService.submitCount == 0)
    }

    // MARK: Ce qui a été signé

    @Test("Paiement en attente enregistré dans le fichier du téléphone, puis effacé")
    func pendingPersisted() throws {
        let store = InMemoryLocalWalletStore()
        let session = AppSession(store: store, config: .testnet)
        let pending = PendingSend(
            trace: PaymentTrace(token: "t", from: "C", destination: "G", units: 5_000_000, nonce: -42, preparedAtLedger: 10, expirationLedger: 130, transactionHash: "ab", transactionMaxTime: 99),
            recipient: MockSendService.mayaAddress, recipientName: nil, drawerTitle: "Main account",
            asset: "xlm", amount: Decimal(string: "0.5")!, signedAt: Date(timeIntervalSince1970: 1_000)
        )
        try session.setPendingSend(pending)
        #expect(store.wallet.pendingSend == pending)
        let json = try String(data: FileLocalWalletStore.encoder.encode(store.wallet), encoding: .utf8)!
        let decoded = try FileLocalWalletStore.decoder.decode(LocalWallet.self, from: Data(json.utf8))
        #expect(decoded.pendingSend == pending)
        try session.setPendingSend(nil)
        #expect(store.wallet.pendingSend == nil)
    }

    // MARK: Tiroirs du vrai service

    @Test("Vrai service : Main puis le wallet de chaque carte, PIN selon la puce, prix du XLM, récents vides")
    func chainContext() async throws {
        let infineon = MockChipReader.secp256k1Key
        let duox = MockChipReader.p256Key
        let session = AppSession(store: InMemoryLocalWalletStore(LocalWallet(account: SavedAccount(
            address: "CMAIN", cards: [
                SavedCard(publicKey: infineon.hex, chip: ChipKind.infineon2Go.rawValue, tokenID: 7, pocket: "CPOCKET1", name: "Banana", color: "banana"),
                SavedCard(publicKey: duox.hex, chip: ChipKind.duox.rawValue, tokenID: 8, pocket: "CPOCKET2", name: "Leaf", color: "leaf"),
            ]
        ))), config: .testnet)
        let snapshot = WalletSnapshot(
            currency: .usd,
            main: DrawerBalance(assets: [AssetAmount(code: "XLM", amount: 999), AssetAmount(code: "USDC", amount: 0)]),
            cards: [
                CardBalance(id: infineon.hex, number: "0007", name: "Banana", color: .banana, assets: [AssetAmount(code: "XLM", amount: 1000)], pocket: "CPOCKET1"),
                CardBalance(id: duox.hex, number: "0008", name: "Leaf", color: .leaf, assets: [], pocket: "CPOCKET2"),
                CardBalance(id: "04ff", number: "····", name: "Card", color: .jungle, assets: [], pocket: nil),
            ],
            weeklyChange: nil, usdPrices: ["XLM": Decimal(string: "0.23")!], fetchedAt: .now
        )
        let service = ChainSendService(
            session: session, wallet: FixedWallet(snapshot: snapshot), signer: MockChipSigner(), mainPasskeys: { _ in [] }
        )
        let context = try await service.fetchContext()
        #expect(context.drawers.map(\.address) == ["CMAIN", "CPOCKET1", "CPOCKET2"], "Carte sans wallet : pas de tiroir")
        #expect(context.drawers[0].kind == .main)
        #expect(context.drawers[0].balance(of: .xlm) == 999)
        #expect(context.drawers[0].usesPin)
        #expect(context.drawers[0].approval == .card, "Sans passkey : une carte, comme avant")
        #expect(context.drawers[1].usesPin, "Infineon : PIN")
        #expect(!context.drawers[2].usesPin, "DUOX : jamais de PIN")
        #expect(context.drawers[1].title == "Banana's wallet")
        #expect(context.usdPrices[.xlm] == Decimal(string: "0.23"))
        #expect(context.recents.isEmpty)
    }
}
