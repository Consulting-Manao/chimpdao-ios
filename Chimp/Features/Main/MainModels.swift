import Foundation

/// Les modèles du compte ouvert, partagés par les onglets : soldes, Grow, mises à jour, historique. Construits une fois par
/// compte (`Slot`) : `MainTabView` est réinitialisé à chaque rendu de `RootView`, et des `@State` posés dans son `init`
/// y bâtiraient à chaque fois un graphe neuf, aussitôt jeté.
final class MainModels {
    let address: String?
    let wallet: WalletViewModel
    /// Les positions du vault, partagées par l'onglet Grow et les pages des tiroirs (tuile « GROWING »).
    let grow: GrowModel
    /// Le code du Main account et des wallets des cartes face à la flotte ; chaque page de tiroir montre le sien.
    let updates: UpdatesModel
    let activity: ActivityViewModel

    /// Le vrai Wallet : soldes lus sur le réseau de la session, prix du XLM par l'oracle de mainnet.
    init(session: AppSession) {
        let config = session.config
        address = session.wallet.account?.address
        // Le vault XLM est Grow lui-même ; les autres vaults DeFindex et les marchés XOXNO, un pot chacun à côté.
        let places = config.features.grow
            ? ChainLendingService.markets(session: session).merging(ChainVaultService.vaults(session: session).filter { $0.key != .defindex }) { $1 }
            : [:]
        let grow = GrowModel(
            service: ChainVaultService(session: session, mark: .defindex),
            savingsService: config.features.grow && !config.issuedAssets.isEmpty ? ChainSavingsService(session: session) : nil,
            places: places,
            sentoraService: config.features.grow && config.integrations?.sentora != nil ? ChainSentoraService(session: session) : nil,
            solvService: config.solv != nil ? ChainSolvService(session: session) : nil,
            solvPricing: config.solv != nil ? StablebondWalletPrices(config: config) : nil,
            priceOracle: ReflectorPriceOracle.shared, history: DefaultsPotHistoryStore(),
            rateReader: XoxnoRateClient(config: config)
        )
        self.grow = grow
        // Le total du Wallet compte les positions de Grow : chaque lecture du Wallet relit Grow avec elle.
        var positions: (@MainActor () async -> GrowPositions)?
        if config.features.grow { positions = { await grow.refresh(); return grow.positions } }
        let wallet = WalletViewModel(dataSource: ChainWalletDataSource(
            session: session, chain: ChainWalletReader(config: config), oracle: ReflectorPriceOracle.shared,
            stablebondPrices: StablebondWalletPrices(config: config), positions: positions
        ), preferences: session.preferences)
        self.wallet = wallet
        updates = UpdatesModel(session: session, service: UpdatesModel.liveService(config, main: address))
        // L'historique : téléphone + RPC du réseau de la session ; les cartes lues par le Wallet complètent celles du téléphone.
        activity = ActivityViewModel(source: ChainActivityDataSource(session: session, walletCards: { [weak wallet] in wallet?.cards ?? [] }))
    }

    /// Le graphe du compte affiché, gardé d'un rendu à l'autre et refait quand le compte change. Pas observé : le lire
    /// pendant un rendu ne déclenche rien.
    final class Slot {
        private var current: MainModels?

        func models(for session: AppSession) -> MainModels {
            if let current, current.address == session.wallet.account?.address { return current }
            let models = MainModels(session: session)
            current = models
            return models
        }
    }
}
