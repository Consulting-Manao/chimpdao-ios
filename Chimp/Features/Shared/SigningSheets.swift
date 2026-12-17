import SwiftUI

extension View {
    /// Feuilles de signature d'Envoyer, Swap et Vault (C5, C6) : qui approuve, PIN, tap. Rien ne les ferme pendant un scan
    /// ni après la signature, et le retour par glissement est bloqué. `what` : le rappel de ce qui est signé.
    func signingSheets<Draft, Prepared: Sendable, Signed, Receipt>(
        _ model: SigningFlowModel<Draft, Prepared, Signed, Receipt>, what: @escaping (Draft) -> LocalizedStringKey
    ) -> some View {
        modifier(SigningSheets(model: model, what: what))
    }
}

private struct SigningSheets<Draft: SigningDraft, Prepared: Sendable, Signed, Receipt: Equatable>: ViewModifier {
    @Bindable var model: SigningFlowModel<Draft, Prepared, Signed, Receipt>
    let what: (Draft) -> LocalizedStringKey

    func body(content: Content) -> some View {
        content
            .blocksSwipeBack(model.isSigningLocked)
            .chimpSheet(
                isPresented: Binding(
                    get: { model.isSigningSheetPresented },
                    set: { isPresented in if !isPresented { model.cancelSigning() } }
                ),
                height: model.currentSigningStep == .pin ? ChimpSize.sheetHeight : ChimpSize.cardTapSheetHeight,
                fitsContent: model.stage == .choosingApprover,
                isDismissDisabled: model.isSigningLocked
            ) {
                sheet
            }
    }

    @ViewBuilder
    private var sheet: some View {
        if model.stage == .choosingApprover, let draft = model.draft {
            ApproveWithSheet(what: what(draft), onPasskey: model.choosePasskey, onCard: model.chooseCard, onCancel: model.cancelSigning)
        } else if let draft = model.draft, let step = model.currentSigningStep {
            switch step {
            case .pin:
                PinSheet(
                    stepLabel: stepLabel(for: .pin),
                    title: pinTitle(draft),
                    subtitle: what(draft),
                    pin: $model.pin,
                    length: model.pinLength,
                    state: $model.pinState,
                    saysNothingWasSent: true,
                    onCancel: { model.cancelSigning() },
                    onComplete: model.pinEntered
                )
            case .tapToRead, .tapToSign:
                let card = tapCard(draft)
                CardTapSheet(
                    cardName: card.name,
                    cardColor: card.color,
                    cardDesign: draft.drawer.design,
                    stepLabel: stepLabel(for: step),
                    title: tapTitle(draft, step: step),
                    what: what(draft),
                    isScanning: model.isSigningLocked,
                    isGettingReady: model.isGettingReady,
                    problem: model.tapProblem.map(message),
                    problemDetails: model.tapProblem == nil ? nil : model.technicalDetails,
                    onScan: model.scanCard,
                    onCancel: model.isSigningLocked ? nil : { model.cancelSigning() }
                )
            }
        }
    }

    /// « Step 1 of 2 · PIN », « Step 3 of 3 · Tap », ou « Last step · Tap » s'il n'y a qu'une étape.
    private func stepLabel(for step: SigningStep) -> LocalizedStringKey {
        let steps = model.signingSteps
        let isPin = step == .pin
        guard steps.count > 1, let index = steps.firstIndex(of: step) else {
            return isPin ? "Last step · PIN" : "Last step · Tap"
        }
        return isPin ? "Step \(index + 1) of \(steps.count) · PIN" : "Step \(index + 1) of \(steps.count) · Tap"
    }

    private func pinTitle(_ draft: Draft) -> LocalizedStringKey {
        if let check = model.cardCheck { return "\(check.cardName)'s PIN" }
        switch draft.drawer.kind {
        case .card(let name, _): return "\(name)'s PIN"
        // Depuis Main, n'importe quelle carte signe : le PIN est celui de la carte qu'on va poser.
        case .main: return "PIN of the card you'll tap"
        }
    }

    /// Carte dessinée au centre des anneaux : celle du tiroir, celle lue au premier tap, ou « n'importe laquelle ».
    private func tapCard(_ draft: Draft) -> (name: String, color: ChimpCardColor?) {
        if let check = model.cardCheck { return (check.cardName, check.cardColor) }
        switch draft.drawer.kind {
        case let .card(name, color): return (name, color)
        // N'importe quelle carte du compte : vignette grise.
        case .main: return ("", nil)
        }
    }

    private func tapTitle(_ draft: Draft, step: SigningStep) -> LocalizedStringKey? {
        if step == .tapToSign, let check = model.cardCheck { return "Tap your \(check.cardName) card again" }
        if case .main = draft.drawer.kind { return "Tap any of your cards" }
        return nil
    }

    /// Tap raté, avant toute signature (textes validés ; NFC : messages de Chimpy de l'onboarding).
    private func message(for problem: TapProblem) -> LocalizedStringKey {
        switch problem {
        case .card(let kind): CardReadingView.message(for: kind)
        case .network: "Couldn't get ready to send. Nothing was sent. Check your connection and try again."
        }
    }
}
