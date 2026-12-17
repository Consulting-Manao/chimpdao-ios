import SwiftUI

/// « + Add an account · tap one of its cards » (I6) : la reconnexion de l'onboarding (A2, PIN d'une Infineon, « Welcome
/// back! »), par-dessus le compte affiché. Quand le compte s'ouvre, l'app affiche son Wallet (l'écran principal est
/// reconstruit pour le nouveau compte, ce parcours disparaît avec lui). Rien n'est signé ni payé.
///
/// Un compte ouvert par passkey se rouvre ici par sa passkey (« Open it with a passkey ») : cartes et passkeys sont
/// des pairs (§5.11), donc aucune des deux n'est l'entrée normale de ce parcours.
struct AddAccountFlow: View {
    @State var model: OnboardingModel
    let onCancel: () -> Void

    var body: some View {
        NavigationStack(path: $model.path) {
            CardReadingView(
                state: model.readingState,
                onCancel: onCancel,
                onUsePasskey: model.canSignInWithPasskey ? { Task { await model.signInWithPasskey() } } : nil,
                passkeyFailure: model.passkey?.failure,
                isUsingPasskey: model.passkey?.isWorking == true
            ) {
                Task { await model.scan() }
            }
            .toolbar(.hidden, for: .navigationBar)
            .swipesBack()
            .navigationDestination(for: OnboardingRoute.self) { route in
                destination(route)
                    .toolbar(.hidden, for: .navigationBar)
            }
        }
        // Une passkey d'une création jamais finie : ses XLM se rendent ici aussi.
        .sheet(isPresented: Binding(
            get: { model.passkey?.stranded != nil || model.passkey?.recoveredTo != nil },
            set: { if !$0 { model.passkey?.dismissRecovery() } }
        )) {
            if let passkey = model.passkey {
                ScrollView {
                    VStack(alignment: .leading, spacing: ChimpSpacing.l) {
                        if let address = passkey.recoveredTo {
                            ChimpFieldMessage(text: "Your XLM were sent to \(DrawerDetailView.shortAddress(address)).", kind: .success)
                        } else {
                            StrandedFeeAccountView(model: passkey)
                        }
                        if let failure = passkey.failure {
                            ChimpFieldMessage(text: untranslated(failure), kind: .error)
                        }
                    }
                    .padding(ChimpSpacing.xxl)
                }
                .presentationDetents([.large])
            }
        }
        .task { model.openReading() }
        // La flotte dit si ce réseau a des comptes à passkey ; sans ça, le lien reste caché.
        .task { await model.refreshPasskeyAvailability() }
    }

    @ViewBuilder
    private func destination(_ route: OnboardingRoute) -> some View {
        switch route {
        case .notAChimpCard:
            NotAChimpCardView(onTryAnother: model.tryAnotherCard)
        case .reconnectPIN:
            if let reconnection = model.reconnection {
                ReconnectPINView(
                    model: reconnection, onBack: model.cancelReconnection,
                    onScan: { Task { await model.scanForReconnection() } }, onOtherCard: model.tryAnotherCard
                )
            }
        case .welcomeBack:
            if let reconnection = model.reconnection {
                WelcomeBackView(model: reconnection, onBack: model.cancelReconnection, onFinish: model.finishWelcomeBack)
            }
        default:
            // Les autres écrans de l'onboarding (création, rejoindre) ne sont pas proposés ici.
            EmptyView()
        }
    }
}
