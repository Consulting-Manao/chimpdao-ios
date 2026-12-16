import SwiftUI

/// Écran d'entrée du déblocage : un ViewModel neuf à chaque ouverture (page d'une carte).
struct UnlockCardScreen: View {
    @State private var model: UnlockCardModel
    let onExit: () -> Void
    let onRemove: () -> Void

    init(card: PINCard, onExit: @escaping () -> Void, onRemove: @escaping () -> Void) {
        _model = State(initialValue: UnlockCardModel.live(card: card))
        self.onExit = onExit
        self.onRemove = onRemove
    }

    var body: some View {
        UnlockCardFlowView(model: model, onExit: onExit, onRemove: onRemove)
            .toolbar(.hidden, for: .navigationBar)
    }
}

/// Débloquer une carte au PIN bloqué : revue, code de déblocage, nouveau PIN deux fois, un tap qui démarre tout seul,
/// nouveau code de déblocage. Même mise en page que le changement de PIN. Textes proposés.
struct UnlockCardFlowView: View {
    @Bindable var model: UnlockCardModel
    let onExit: () -> Void
    /// Carte bloquée pour de bon : la retirer du compte (« I lost a card », une autre carte ou une passkey signe).
    var onRemove: (() -> Void)?

    @FocusState private var isCodeFocused: Bool

    var body: some View {
        Group {
            switch model.screen {
            case .review:
                review
            case .code:
                code
            case .new, .confirmNew:
                newPIN
            case .unlockCode:
                UnlockCodeView(code: model.unlockCode, isRehearsal: false, replacesOldCode: true, onDone: model.acknowledgeUnlockCode)
            case .unknownOutcome:
                PINUnknownOutcomeView(
                    card: model.card,
                    chimpy: "The card moved away before it answered. I can't tell if the code worked.",
                    detail: "Tap the card once more to finish: I'll look at it without sending the code again, and save your new PIN.",
                    action: "Check my card",
                    technicalDetails: model.problem?.technicalDetails,
                    isBusy: model.isBusy,
                    onCheck: { Task { await model.settle() } },
                    onExit: nil
                )
            case .lockedForGood:
                lockedForGood
            case .done(let codeLost):
                PINDoneView(
                    title: "\(model.card.name) is unlocked",
                    detail: "Use your new PIN from now on. The old one doesn't work anymore.",
                    notice: codeLost ? "Its new unlock code couldn't be shown. Change the PIN to get one." : nil,
                    onExit: onExit
                )
            }
        }
        .blocksSwipeBack(model.blocksLeaving)
        .chimpSheet(
            isPresented: Binding(get: { model.isShowingTapSheet }, set: { if !$0 { model.cancelTapSheet() } }),
            height: ChimpSize.cardTapSheetHeight,
            isDismissDisabled: model.isBusy
        ) {
            CardTapSheet(
                cardName: model.card.name,
                cardColor: model.card.color,
                cardDesign: model.card.design,
                title: "Tap your \(model.card.name) card",
                what: "Unlocking \(model.card.name) and saving your new PIN. Nothing is signed or moved.",
                isScanning: model.isBusy,
                problem: model.problem.map { Self.message(for: $0.kind, card: model.card.name) },
                problemDetails: model.problem?.technicalDetails,
                onScan: { Task { await model.scan() } },
                onCancel: model.isBusy ? nil : { model.cancelTapSheet() }
            )
        }
    }

    private func back() {
        if !model.back() { onExit() }
    }

    // MARK: Revue

    private var review: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "Unlock \(model.card.name)?", subtitle: "N°\(model.card.number)", onBack: model.isBusy ? nil : { back() })
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ChimpCard(name: model.card.name, color: model.card.color, number: model.card.number)
                        .frame(width: 210)
                        .rotationEffect(ChimpMotion.Bob.tiltedCardAngle)
                        .chimpBob(duration: 3.4)
                        .frame(maxWidth: .infinity)
                        .padding(.top, ChimpSpacing.l)
                        .padding(.bottom, 30)
                    Text("What happens")
                        .chimpFont(.displayS)
                        .foregroundStyle(.chimpTextPrimary)
                        .accessibilityAddTraits(.isHeader)
                    ChimpReviewSteps(steps: [
                        Text("You type the unlock code you wrote down"),
                        Text("You pick a new PIN: unlocking clears the blocked one"),
                        Text("You tap the card once. It checks the code, saves your new PIN and gives you a new unlock code."),
                    ])
                    .padding(.top, ChimpSpacing.sm)
                    ChimpNoticeBanner(text: "The card counts every wrong code, and after a few it locks for good. Type it carefully.")
                        .padding(.top, ChimpSpacing.l)
                }
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.top, ChimpSpacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
            ChimpButton("Continue", action: model.continueFromReview)
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.vertical, ChimpSpacing.l)
        }
        .background(Color(.chimpBackground))
    }

    // MARK: Code

    private var code: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "Your unlock code", subtitle: "\(model.card.name) · N°\(model.card.number)", step: 1, steps: 3, onBack: back)
            VStack(alignment: .leading, spacing: ChimpSpacing.l) {
                ChimpySays(text: "Type the 16-character code you wrote down when you set up this card's PIN.", pose: .teacher)
                ChimpInputField {
                    TextField("Unlock code", text: $model.pukEntry, prompt: Text(verbatim: "0123 4567 89ab cdef").foregroundStyle(Color(.chimpTextSecondary)))
                        .chimpFont(.fieldL)
                        .monospaced()
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isCodeFocused)
                        .submitLabel(.continue)
                        .onSubmit(model.submitCode)
                }
                if let message = codeMessage {
                    ChimpFieldMessage(text: message, kind: .error)
                }
            }
            .padding(.horizontal, ChimpSpacing.xxl)
            .padding(.top, ChimpSpacing.xl)
            Spacer(minLength: ChimpSpacing.l)
            ChimpButton("Continue", action: model.submitCode)
                .disabled(model.pukEntry.isEmpty)
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.vertical, ChimpSpacing.l)
        }
        .background(Color(.chimpBackground))
        .onAppear { isCodeFocused = true }
    }

    private var codeMessage: LocalizedStringKey? {
        switch model.codeProblem {
        case .badFormat: "That's not an unlock code. It has 16 digits and letters from a to f. Nothing was sent to the card."
        case .wrong(let triesLeft): "That code is wrong. The card has \(triesLeft) tries left. Check it before you tap again."
        case .notUnlocked: "The card is still blocked, so the code didn't work. It may have counted as a try. Check the code before you try again."
        case nil: nil
        }
    }

    // MARK: Nouveau PIN

    private var newPIN: some View {
        VStack(spacing: 0) {
            ChimpHeader(
                title: model.screen == .new ? "Pick a new 4-digit PIN" : "Type it again",
                subtitle: "\(model.card.name) · N°\(model.card.number)",
                step: model.screen == .new ? 2 : 3, steps: 3, onBack: back
            )
            ChimpPinPad(pin: $model.pinEntry, length: ChangePINModel.pinLength, state: $model.pinState, onComplete: { model.pinCompleted($0) }) {
                ChimpySays(text: model.screen == .new ? "Pick one you won't forget. I don't keep a copy." : "Once more, to be sure.", pose: .banana)
                    .padding(.top, ChimpSpacing.xl)
            }
            .padding(.horizontal, ChimpSpacing.lg)
            .padding(.bottom, ChimpSpacing.l)
        }
        .background(Color(.chimpBackground))
    }

    // MARK: Plus d'essai

    private var lockedForGood: some View {
        VStack(spacing: ChimpSpacing.l) {
            Spacer(minLength: ChimpSpacing.l)
            Image(systemName: "lock.fill")
                .font(.system(size: ChimpSize.pinDot, weight: .heavy))
                .foregroundStyle(.chimpNegative)
                .accessibilityHidden(true)
            Text("\(model.card.name) is locked for good")
                .chimpFont(.displayL)
                .foregroundStyle(.chimpTextPrimary)
                .accessibilityAddTraits(.isHeader)
            Text("The card has no tries left, and no code can open it now. Money in its own wallet can't be spent any more. Remove it from your account so it can't be used.")
                .chimpFont(.bodyL)
                .lineSpacing(4)
                .foregroundStyle(.chimpTextSecondary)
            Spacer(minLength: ChimpSpacing.l)
            if let onRemove {
                ChimpButton("Remove this card", action: onRemove)
                ChimpButton("Not now", kind: .secondary, action: onExit)
            } else {
                ChimpButton("Done", action: onExit)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, ChimpSpacing.xxl)
        .padding(.bottom, ChimpSpacing.l)
        .frame(maxWidth: .infinity)
        .background(Color(.chimpBackground))
    }

    /// Textes proposés.
    static func message(for kind: ChangePINProblem.Kind, card: String) -> LocalizedStringKey {
        switch kind {
        case .card(let kind): CardReadingView.message(for: kind)
        case .otherCard: "That's not \(card). Tap \(card) to unlock it. Nothing was sent to the card."
        case .noPIN: "This card can't be unlocked. Nothing was changed."
        }
    }
}
