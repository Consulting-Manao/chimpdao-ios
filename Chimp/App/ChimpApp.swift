import SwiftUI

@main
struct ChimpApp: App {
    /// La session et le verrou de l'app (obligatoire dès qu'un compte est ouvert).
    @State private var session: AppSession
    @State private var lock: AppLock
    @Environment(\.scenePhase) private var scenePhase

    /// Chimp Admin (configuration Admin) : verrouillée par Face ID à chaque ouverture.
    static var isAdminApp: Bool {
        #if CHIMP_ADMIN_APP
        true
        #else
        false
        #endif
    }

    /// L'app hôte des tests : ni sons, ni verrou sur les graines que les tests gardent et relisent.
    static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        ChimpFonts.register()
        let session = AppSession.live(config: ChimpNetworkConfig.forThisBuild())
        _session = State(initialValue: session)
        _lock = State(initialValue: Self.lock(for: session))
    }

    /// Réglage « Sounds » (I2), lu à chaque son, et le verrou de cette session.
    private static func lock(for session: AppSession, following previous: AppLock? = nil) -> AppLock {
        let preferences = session.preferences
        ChimpSoundPlayer.shared.isEnabled = { preferences.soundsEnabled }
        return AppLock(session: session, alwaysLocked: isAdminApp, vault: isRunningTests ? FeeKeyVault() : .shared, following: previous)
    }

    /// Reconstruit la session sur un autre réseau (Réglages › Network). Chaque réseau a ses
    /// propres fichiers, donc on retrouve le compte de celui qu'on rejoint, s'il y en a un.
    private func switchNetwork(to network: StellarNetwork) {
        guard ChimpNetworkChoice.current != network else { return }
        ChimpNetworkChoice.current = network
        // La personne vient de choisir le réseau dans Settings : l'app ouverte le reste si son propriétaire y a été vérifié.
        reload(following: lock)
    }

    /// Relit le wallet du réseau choisi : une session neuve, et son verrou.
    private func reload(following previous: AppLock? = nil, isAutomaticRetry: Bool = false) {
        session = AppSession.live(config: ChimpNetworkConfig.forThisBuild(), isAutomaticRetry: isAutomaticRetry)
        lock = Self.lock(for: session, following: previous)
    }

    var body: some Scene {
        WindowGroup {
            #if CHIMP_ADMIN_APP
            // Chimp Admin : les cartes et les outils, jamais le wallet.
            AdminAppRoot(session: session, lock: lock)
                // Un autre réseau, une autre session : tout ce qui en dépend (le verrou, ses écrans) est reconstruit.
                .id(ObjectIdentifier(session))
                .chimpReadsScreenInsets()
                .environment(\.chimpFeatures, session.config.features)
                .environment(\.chimpNetwork, session.network)
                .environment(\.chimpSwitchNetwork, SwitchNetworkAction(perform: switchNetwork))
            #else
            RootView(session: session, lock: lock, onRetry: { reload() })
                // Un autre réseau, une autre session : tout ce qui en dépend (le verrou, les dessins des cartes) est reconstruit.
                .id(ObjectIdentifier(session))
                .chimpReadsScreenInsets()
            #if DESIGN_CATALOG
                .modifier(SwapDemoLaunch())
                .modifier(VaultDemoLaunch())
                .modifier(CrossChainDemoLaunch())
                .modifier(RozoDemoLaunch())
                .modifier(EasterEggDemoLaunch())
            #endif
                // Les fonctions du réseau (Swap, Grow, Add money, CETES), pour tous les écrans, démos comprises.
                .environment(\.chimpFeatures, session.config.features)
                .environment(\.chimpNetwork, session.network)
                .environment(\.chimpSwitchNetwork, SwitchNetworkAction(perform: switchNetwork))
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active, session.retriesWhenActive { reload(isAutomaticRetry: true) }
                }
            #endif
        }
    }
}
