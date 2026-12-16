import SwiftUI

/// Ajouter une passkey au Main, ou en retirer une (non dessiné : composé des pièces de G6 · Remove a card). La feuille
/// des passkeys d'iOS, le PIN et le tap se posent sur la revue ; le retour est bloqué pendant la signature et l'envoi.
struct PasskeyChangeFlowView: View {
    @Bindable var model: PasskeyChangeModel
    let onExit: (_ changed: Bool) -> Void

    private var isAdding: Bool { model.mode == .add }

    /// La passkey retirée, nommée comme sur la liste.
    private var removedTail: String? {
        if case .remove(let key) = model.mode { return MainPasskeysSection.tail(key) }
        return nil
    }

    var body: some View {
        Group {
            switch model.screen {
            case .review: review
            case .sending: sending
            case .done: done
            }
        }
        .background(Color(.chimpBackground))
        .blocksSwipeBack(model.blocksLeaving || model.screen != .review)
        .task(id: model.fundingAddress) { await model.waitForFunding() }
        .task { await model.checkFeeAtRisk() }
        .chimpSheet(
            isPresented: Binding(
                get: { model.isShowingPINSheet || model.isShowingTapSheet || model.isChoosingApprover },
                set: { if !$0 { model.cancelSigning() } }
            ),
            height: model.isShowingPINSheet ? ChimpSize.sheetHeight : ChimpSize.cardTapSheetHeight,
            fitsContent: model.isChoosingApprover,
            isDismissDisabled: model.isBusy
        ) {
            if model.isChoosingApprover {
                ApproveWithSheet(
                    what: isAdding ? "Adding a passkey to Main." : "Removing a passkey from Main.",
                    onPasskey: { Task { await model.signWithPasskey() } }, onCard: model.signWithCard, onCancel: model.cancelSigning
                )
            } else if model.isShowingPINSheet {
                PinSheet(
                    stepLabel: "PIN",
                    title: "Your card's PIN",
                    subtitle: isAdding ? "Adding a passkey to Main" : "Removing a passkey from Main",
                    pin: $model.pin,
                    length: PasskeyChangeModel.pinLength,
                    state: $model.pinState,
                    onCancel: { model.cancelSigning() },
                    onComplete: model.pinEntered
                )
            } else {
                CardTapSheet(
                    cardName: "",
                    cardColor: nil,
                    title: "Tap one of your cards",
                    what: isAdding ? "Adding a passkey to Main." : "Removing a passkey from Main.",
                    isScanning: model.isBusy,
                    isGettingReady: model.isGettingReady,
                    problem: model.problem.map { Self.message(for: $0) },
                    problemDetails: model.problem.flatMap { Self.details(for: $0) },
                    onScan: { Task { await model.scan() } },
                    onCancel: model.isBusy ? nil : { model.cancelSigning() }
                )
            }
        }
    }

    // MARK: Revue

    private var review: some View {
        VStack(spacing: 0) {
            ChimpHeader(
                title: isAdding ? "Add a passkey" : "Remove this passkey",
                subtitle: removedTail.map { "Main · \($0)" as LocalizedStringKey } ?? "Main",
                onBack: model.isBusy ? nil : { onExit(false) }
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // La passkey est faite : il ne reste que les XLM de son compte de frais, puis l'approbation, qui
                    // s'ouvre d'elle-même à leur arrivée.
                    if let address = model.fundingAddress {
                        FeeAccountFundingView(address: address)
                        Text("Your passkey is saved. Once the XLM arrive, Main approves it.")
                            .chimpFont(.caption)
                            .foregroundStyle(.chimpTextSecondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.top, ChimpSpacing.m)
                    } else {
                        Text("What happens")
                            .chimpFont(.displayS)
                            .foregroundStyle(.chimpTextPrimary)
                            .accessibilityAddTraits(.isHeader)
                        ChimpReviewSteps(steps: isAdding
                            ? [
                                Text("Your iPhone makes a passkey for Main"),
                                Text("A card or a passkey of Main approves it"),
                                Text("You can then open Main on another phone with it"),
                            ]
                            : [
                                Text("A card or a passkey of Main approves it"),
                                Text("This passkey can no longer open Main"),
                                Text("Main's other cards and passkeys work as before"),
                            ])
                            .padding(.top, ChimpSpacing.sm)
                    }
                    if let balance = model.feeAtRisk {
                        VStack(alignment: .leading, spacing: ChimpSpacing.sm) {
                            ChimpNoticeBanner(
                                text: model.canMoveFee
                                    ? "This passkey unlocks your fee account, which holds \(FeeAccount.xlm(balance)) XLM. Once it's gone, only this iPhone can use that account: a reinstall or another phone would ask for \(FeeAccount.activationXLM) XLM again. Move it to another passkey first."
                                    : "This passkey unlocks your fee account, which holds \(FeeAccount.xlm(balance)) XLM. Once it's gone, only this iPhone can use that account: a reinstall or another phone would ask for \(FeeAccount.activationXLM) XLM again.",
                                marker: .error
                            )
                            if model.canMoveFee {
                                ChimpButton("Move it to another passkey", kind: .secondary, isLoading: model.isBusy) {
                                    Task { await model.moveFeeAccount() }
                                }
                                .disabled(model.isBusy)
                            }
                        }
                        .padding(.top, ChimpSpacing.l)
                    }
                    if let problem = model.problem, !model.isShowingTapSheet {
                        VStack(alignment: .leading, spacing: ChimpSpacing.xs) {
                            ChimpySays(text: Self.message(for: problem), pose: .head)
                            if let details = Self.details(for: problem) { ChimpTechnicalDetails(details: details) }
                        }
                        .padding(.top, ChimpSpacing.m)
                    }
                }
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.top, ChimpSpacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
            if model.fundingAddress == nil {
                ChimpButton(isAdding ? "Add a passkey" : "Remove it", isLoading: model.isBusy) { Task { await model.start() } }
                    .padding(.horizontal, ChimpSpacing.xxl)
                    .padding(.top, ChimpSpacing.ml)
                    .padding(.bottom, ChimpSpacing.l)
            }
        }
    }

    // MARK: Envoi

    private var sending: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: model.isFailed ? "Not quite there" : (isAdding ? "Adding the passkey" : "Removing the passkey"),
                        subtitle: model.isFailed ? "Nothing is lost" : "Keep the app open")
            ScrollView {
                VStack(alignment: .leading, spacing: ChimpSpacing.l) {
                    ChimpProgressSteps(steps: PasskeyChangeModel.Step.allCases.map { step in
                        ChimpProgressStep(id: step.rawValue, label: Text(label(step)), state: state(of: step))
                    })
                    if case .failed(_, let problem) = model.phase {
                        VStack(alignment: .leading, spacing: ChimpSpacing.xs) {
                            ChimpySays(text: problem.kind == .notConfirmed
                                ? "It was sent, but Stellar doesn't show it yet. Check again in a moment. Nothing is sent twice."
                                : CreatingAccountView.message(for: problem.kind), pose: .head)
                            ChimpTechnicalDetails(details: problem.technicalDetails)
                        }
                    } else {
                        ChimpySays(text: "Hang on, I'm telling your account. It takes a few seconds.", pose: .banana)
                    }
                }
                .padding(.top, ChimpSpacing.xl)
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.bottom, ChimpSpacing.l)
            }
            .scrollBounceBehavior(.basedOnSize)
            Group {
                if case .failed(_, let problem) = model.phase {
                    VStack(spacing: ChimpSpacing.xs) {
                        if problem.needsNewTap {
                            ChimpButton("Approve again", action: model.newTapAfterFailure)
                        } else {
                            ChimpButton(problem.kind == .notConfirmed ? "Check again" : "Try again", action: model.retry)
                        }
                        ChimpButton("Not now", kind: .link) { onExit(false) }
                    }
                } else {
                    ChimpButton("Done", isLoading: true) {}
                        .disabled(true)
                }
            }
            .padding(.horizontal, ChimpSpacing.xxl)
            .padding(.vertical, ChimpSpacing.l)
        }
    }

    private func state(of step: PasskeyChangeModel.Step) -> ChimpProgressStep.State {
        switch model.phase {
        case .running(let current): step < current ? .done : (step == current ? .current : .todo)
        case .failed(let failed, _): step < failed ? .done : (step == failed ? .failed : .todo)
        }
    }

    private func label(_ step: PasskeyChangeModel.Step) -> LocalizedStringKey {
        switch step {
        case .sending: isAdding ? "Adding the passkey to Main" : "Removing the passkey from Main"
        case .confirming: "Confirming on Stellar"
        }
    }

    // MARK: Fin

    private var done: some View {
        VStack(spacing: ChimpSpacing.l) {
            Spacer(minLength: ChimpSpacing.l)
            Image(.chimpyStand)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 200)
                .accessibilityHidden(true)
            Text(isAdding ? "Your passkey opens Main" : "The passkey is gone")
                .chimpFont(.displayL)
                .foregroundStyle(.chimpTextPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(isAdding
                 ? "On a new phone, open Main with this passkey or with one of your cards."
                 : "It can't open Main anymore. Main's other cards and passkeys work as before.")
                .chimpFont(.bodyL)
                .lineSpacing(4)
                .foregroundStyle(.chimpTextSecondary)
            Spacer(minLength: ChimpSpacing.l)
            ChimpButton("Done") { onExit(true) }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, ChimpSpacing.xxl)
        .padding(.bottom, ChimpSpacing.l)
        .frame(maxWidth: .infinity)
    }

    // MARK: Textes

    static func message(for problem: PasskeyChangeModel.Problem) -> LocalizedStringKey {
        switch problem {
        case .card(let kind, _): CardReadingView.message(for: kind)
        case .notAMember: "That card isn't one of yours. Tap a card of your account. Nothing was sent."
        case .network: "I couldn't reach Stellar. Check your connection and try again. Nothing was sent."
        case .pendingPayment: "A payment is still being checked. Open Send to see how it ended, then try again."
        case .passkey(let text): LocalizedStringKey(text)
        case .full: "Main already has \(PasskeyWebAuthn.maxPasskeys) passkeys, the most it can hold. Remove one first."
        case .needsUpdate: "Main runs older code that can't take a passkey yet. Your fee account is ready to pay for the update: open Main's Code page, update it with a card, then add the passkey."
        }
    }

    static func details(for problem: PasskeyChangeModel.Problem) -> String? {
        switch problem {
        case .card(_, let details), .notAMember(let details), .network(let details): details
        case .pendingPayment, .passkey, .full, .needsUpdate: nil
        }
    }
}
