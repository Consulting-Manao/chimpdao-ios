import SwiftUI

/// Écran de départ : l'onboarding tant qu'aucun compte n'est ouvert sur ce téléphone, puis le Wallet.
struct RootView: View {
    let session: AppSession
    let lock: AppLock
    /// Fichier du wallet illisible : « Try again » relit le wallet (session neuve).
    let onRetry: () -> Void
    /// Les dessins imprimés des cartes (NFT). Ici et pas dans les onglets : l'onboarding et la reconnexion nomment des
    /// cartes eux aussi, et changer de compte ne doit pas faire tout relire.
    @State private var cardArt: CardArtStore
    @State private var main = MainModels.Slot()

    init(session: AppSession, lock: AppLock, onRetry: @escaping () -> Void) {
        self.session = session
        self.lock = lock
        self.onRetry = onRetry
        _cardArt = State(initialValue: CardArtStore(reader: ChainCardArtReader(config: session.config)))
    }

    var body: some View {
        Group {
            if session.loadError != nil {
                WalletUnreadableView(onRetry: onRetry)
            } else if !session.showsOnboarding {
                // Un écran principal par compte : changer de compte (I6) le reconstruit, avec ses soldes et son historique.
                MainTabView(session: session, models: main.models(for: session), cardArt: cardArt)
                    .id(session.wallet.account?.address)
                    .transition(.opacity)
            } else {
                OnboardingFlow(model: .live(session: session))
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: session.showsOnboarding)
        .chimpWindowStyle(session.preferences.look.interfaceStyle)
        .chimpAppLock(lock, style: session.preferences.look.interfaceStyle)
        // Arrivée sur un autre compte (ou plus de compte) : l'app ouverte le reste ; plus de compte, plus de verrou.
        .onChange(of: session.wallet.account?.address) {
            Task { await lock.accountDidChange() }
        }
        // Testnet (ChimpDAO publique, Chimp Dev) : au premier lancement, une fenêtre à valider. Jamais sur le mainnet.
        .alert(TestnetNotice.title, isPresented: Binding(
            get: { session.network == .testnet && !session.preferences.hasAcceptedTestnetNotice },
            set: { _ in }
        )) {
            Button(TestnetNotice.accept) { session.preferences.hasAcceptedTestnetNotice = true }
        } message: {
            Text(TestnetNotice.message)
        }
        .environment(\.chimpCardArtStore, cardArt)
        .environment(session)
        .environment(lock)
    }
}

/// Le fichier du wallet n'a pas pu être lu au lancement (iPhone verrouillé : `NSFileProtectionComplete`) : ni onboarding,
/// ni écriture par-dessus ; l'app le relit d'elle-même une fois au premier plan (`AppSession.retriesWhenActive`), et
/// « Try again » le relit à la demande.
private struct WalletUnreadableView: View {
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("ChimpDAO can't read your wallet yet. Unlock your iPhone, then try again.")
                .chimpFont(.bodyL)
                .lineSpacing(6)
                .foregroundStyle(.chimpOnHeaderPrimary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
                .frame(maxHeight: .infinity)
            ChimpButton("Try again", size: .regular, action: onRetry)
                .padding(.horizontal, ChimpSpacing.fullScreenMargin)
                .padding(.bottom, ChimpSpacing.xl)
        }
        .chimpFullScreenBackground(patternOpacity: 0.12)
    }
}
