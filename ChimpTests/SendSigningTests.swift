import Foundation
import Testing
@testable import ChimpDAO

/// Parcours Envoyer prêt sur la vérification : 10 USDC pour Maya, depuis `drawerID`, sur le service factice sans délai.
/// Partagé avec les autres histoires de l'envoi de cette tranche.
func reviewReadySend(
    drawerID: String,
    order: SigningOrder = .pinThenTap,
    cards: MockSendService.CardSetup = .allWithPin
) async -> (SendFlowModel, MockSendService) {
    let service = MockSendService(cardSetup: cards, delay: .zero, nfcDelay: .zero)
    let model = SendFlowModel(service: service, signingOrder: order, timing: .immediate)
    await model.load()
    model.choose(SendContact(id: "maya", name: "Maya", color: .pink, address: MockSendService.mayaAddress))
    model.select(drawerID: drawerID)
    model.setAmount(10)
    model.continueToReview()
    return (model, service)
}

func hasSent(_ model: SendFlowModel) -> Bool {
    if case .finished(.sent) = model.signingStage { return true }
    return false
}

/// Déroulé de la signature (C4 → C5 / C6) dans les deux ordres PIN / tap, avec le service factice.
struct SendSigningTests {
    @Test("PIN puis tap : ce qui est vérifié est ce qui est signé, un PIN incomplet est ignoré, un seul tap signe avec ce PIN")
    func pinThenTap() async {
        let (model, service) = await reviewReadySend(drawerID: "main", order: .pinThenTap)
        #expect(model.draft?.network == .testnet)
        #expect(model.draft?.amount == 10)
        #expect(model.draft?.recipient.address == MockSendService.mayaAddress)
        #expect(model.signingSteps == [.pin, .tapToSign])

        model.confirmReview()
        await eventually { model.signingStage == .enteringPin }
        model.pinEntered("12")
        #expect(model.signingStage == .enteringPin)

        model.pinEntered("1234")
        #expect(model.signingStage == .scanning(.tapToSign), "Le scan démarre tout seul, sans « Scan my card »")

        await eventually { hasSent(model) }
        #expect(hasSent(model))
        #expect(service.readCount == 0)
        #expect(service.signCount == 1)
        #expect(service.lastPin == "1234")
        #expect(model.pin.isEmpty, "Le PIN est effacé dès la signature")
    }

    @Test("Tap puis PIN : lecture de la carte, PIN pour la carte lue, second tap qui signe", arguments: ["0421", "main"])
    func tapThenPin(drawerID: String) async {
        let (model, service) = await reviewReadySend(drawerID: drawerID, order: .tapThenPin, cards: .mixed)
        #expect(model.signingSteps == [.tapToRead, .pin, .tapToSign])

        model.confirmReview()
        // Pas de PIN avant le premier tap : il démarre tout seul, une fois la préparation finie.
        await eventually { model.signingStage == .enteringPin }
        #expect(model.cardCheck == CardCheck(cardName: "Jungle", cardColor: .jungle, usesPin: true))
        #expect(service.signCount == 0, "Le premier tap ne signe rien")

        model.pinEntered("4321")
        #expect(model.signingStage == .scanning(.tapToSign))
        await eventually { hasSent(model) }
        #expect(service.readCount == 1)
        #expect(service.signCount == 1)
        #expect(service.lastPin == "4321")
    }

    @Test("Carte sans PIN (DUOX) : un seul tap, dans les deux ordres, sans PIN envoyé, même dans un compte mixte", arguments: SigningOrder.allCases)
    func cardWithoutPin(order: SigningOrder) async {
        let (model, service) = await reviewReadySend(drawerID: "0421", order: order, cards: .noPin)
        #expect(model.signingSteps == [.tapToSign])

        model.confirmReview()
        #expect(model.isSigningLocked, "Préparation")
        // Pas de PIN : « Looks good » ouvre directement la fenêtre NFC, sans « Scan my card ».
        await eventually { hasSent(model) }
        #expect(service.readCount == 0)
        #expect(service.signCount == 1)
        #expect(service.lastPin == nil)

        let (mixed, _) = await reviewReadySend(drawerID: "0688", order: order, cards: .mixed)
        #expect(mixed.signingSteps == [.tapToSign])
    }

    @Test("« Looks good » et « Scan my card » tapés deux fois : une seule préparation, une seule signature")
    func noDoubleSend() async {
        let (model, service) = await reviewReadySend(drawerID: "0421", order: .pinThenTap)
        model.confirmReview()
        model.confirmReview()
        await eventually { model.signingStage == .enteringPin }

        model.pinEntered("1234")
        model.scanCard()
        model.scanCard()
        await eventually { hasSent(model) }
        #expect(service.prepareCount == 1)
        #expect(service.signCount == 1)

        model.confirmReview()
        #expect(service.prepareCount == 1, "Rien ne repart une fois signé")
    }

    @Test("Verrous et annulation : le PIN s'ouvre tout de suite, « Cancel » efface tout, impossible pendant un scan, tout est verrouillé une fois signé")
    func locksAndCancel() async {
        let (model, service) = await reviewReadySend(drawerID: "0421", order: .pinThenTap)
        #expect(!model.isSigningLocked)
        model.confirmReview()
        #expect(model.signingStage == .enteringPin, "Le PIN s'ouvre tout de suite, la préparation se fait pendant la saisie")
        #expect(!model.isSigningLocked)
        await eventually { model.signingStage == .enteringPin && service.prepareCount == 1 }
        model.pin = "12"
        model.cancelSigning()
        #expect(model.signingStage == .idle)
        #expect(model.pin.isEmpty)

        model.confirmReview()
        await eventually { service.prepareCount == 2 }
        model.pinEntered("1234")
        #expect(model.isSigningLocked, "Scan")
        model.cancelSigning()
        #expect(model.signingStage == .scanning(.tapToSign), "Un scan en cours ne s'annule pas")
        await eventually { hasSent(model) }
        #expect(model.isSigningLocked, "Signé puis envoyé")
        #expect(!model.isSigningSheetPresented)
    }

    @Test("PIN tapé avant la fin de la préparation : « Getting ready », le scan attend, rien n'est signé avant, puis une seule signature")
    func pinFasterThanNetwork() async {
        let (model, service) = await reviewReadySend(drawerID: "0421", order: .pinThenTap)
        service.delay = .milliseconds(100)
        #expect(!model.isGettingReady)
        model.confirmReview()
        model.pinEntered("1234")
        #expect(model.signingStage == .scanning(.tapToSign))
        #expect(model.isGettingReady, "La feuille ne dit pas encore de poser la carte")
        #expect(service.signCount == 0, "Rien n'est signé avant la fin de la préparation")

        await eventually { hasSent(model) }
        #expect(!model.isGettingReady)
        #expect(service.prepareCount == 1)
        #expect(service.signCount == 1)
    }

    @Test("Préparation ratée, PIN complet ou en cours de saisie : retour à la vérification avec le message, PIN effacé, rien de signé", arguments: [true, false])
    func preparationFails(pinComplete: Bool) async {
        let (model, service) = await reviewReadySend(drawerID: "0421", order: .pinThenTap)
        service.delay = .milliseconds(50)
        service.nextPrepareError = StellarError.rpc("down")
        model.confirmReview()
        if pinComplete { model.pinEntered("1234") } else { model.pin = "12" }
        await eventually { model.signingStage == .idle }
        #expect(model.signingErrorMessage != nil)
        #expect(!model.isGettingReady)
        #expect(model.pin.isEmpty)
        #expect(service.signCount == 0)
    }

    @Test("Fenêtre NFC fermée : retour à la feuille du tap, sans relance ; « Scan my card » relance")
    func nfcClosedNoRelaunch() async {
        let (model, service) = await reviewReadySend(drawerID: "0421", order: .pinThenTap)
        service.nextSignError = ChipError.cancelled
        model.confirmReview()
        model.pinEntered("1234")
        await eventually { model.signingStage == .waitingForTap(.tapToSign) && service.signCount == 1 }
        for _ in 0..<20 { await Task.yield() }
        #expect(service.signCount == 1, "Pas de nouvelle fenêtre NFC toute seule")
        #expect(model.pin == "1234")

        model.scanCard()
        await eventually { hasSent(model) }
        #expect(service.signCount == 2)
        #expect(service.lastPin == "1234")
    }
}
