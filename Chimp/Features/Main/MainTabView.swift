import SwiftUI

/// Coque de l'app : onglets Wallet / Grow / Activity et barre d'onglets du design system.
/// Chaque onglet a sa propre pile de navigation pour les écrans à venir. La barre d'onglets
/// appartient à l'écran racine de chaque onglet : les écrans poussés la recouvrent
/// (les flux d'action s'ouvrent sans barre d'onglets).
struct MainTabView: View {
    @State private var selection = ChimpTab.wallet
    /// Gardé ici pour que les soldes restent chargés quand on change d'onglet.
    @State private var walletModel: WalletViewModel
    private let session: AppSession
    private let config: ChimpNetworkConfig
    /// Écrans poussés dans l'onglet Wallet.
    @State private var walletPath: [WalletRoute] = []
    @Environment(\.scenePhase) private var scenePhase
    /// Gardé ici pour que l'historique reste affiché quand on change d'onglet.
    @State private var activityModel: ActivityViewModel
    /// Écran d'état d'un paiement en attente, ouvert depuis l'Activity.
    @State private var isShowingPendingSend = false
    /// « Pay again » ou « Send back » depuis un reçu de l'Activity : Envoyer prérempli.
    @State private var prefilledSend: SendPrefill?
    /// « Swap again » depuis un reçu de l'Activity : Swap prérempli.
    @State private var prefilledSwap: SwapPrefill?
    /// Le compte de frais du Main ouvert : à activer, ou qui baisse (bandeau du Wallet).
    @State private var feeAccount: FeeAccountStatus?
    /// Les positions du vault, partagées par l'onglet Grow et les pages des tiroirs (tuile « GROWING »).
    @State private var growModel: GrowModel
    /// Le code du Main account et des wallets des cartes face à la flotte ; chaque page de tiroir montre le sien.
    @State private var updatesModel: UpdatesModel
    /// La pop-up « An update is ready » du Wallet.
    @State private var isShowingUpdateNotice = false
    /// Le compte de frais à mettre en place : annoncé une fois par lancement et par compte, avant toute mise à jour (qui
    /// ne pourrait pas être payée sans lui).
    @State private var isShowingFeeSetup = false
    @State private var feeSetupAnnouncedFor: String?
    /// « Set up » en cours : un second appui ouvrirait une seconde feuille de passkey, qu'iOS refuse.
    @State private var isSettingUpFees = false
    /// Le compte de frais de ce téléphone est vide, et le Main a d'autres passkeys que celle dont il vient.
    @State private var feeHasOtherPasskeys = false
    @State private var otherFeePasskeyNote: String?
    /// Les dessins imprimés des cartes du compte (NFT), lus avec les soldes. Tenu par `RootView`.
    private let cardArt: CardArtStore
    /// Écrans poussés dans l'onglet Grow.
    @State private var growPath: [GrowRoute] = []
    #if DESIGN_CATALOG
    @State private var isShowingCatalog = false
    #endif

    /// Le vrai Wallet : soldes lus sur le réseau de la session (celui de ce build), prix du XLM par l’oracle de mainnet.
    init(session: AppSession, cardArt: CardArtStore) {
        let config = session.config
        self.session = session
        self.config = config
        self.cardArt = cardArt
        let grow = GrowModel(
            service: ChainVaultService(session: session),
            savingsService: config.features.grow && !config.issuedAssets.isEmpty ? ChainSavingsService(session: session) : nil,
            lendingServices: config.features.grow ? ChainLendingService.markets(session: session) : [:],
            sentoraService: config.features.grow && config.integrations?.sentora != nil ? ChainSentoraService(session: session) : nil,
            solvService: config.solv != nil ? ChainSolvService(session: session) : nil,
            solvPricing: config.solv != nil ? StablebondWalletPrices(config: config) : nil,
            priceOracle: ReflectorPriceOracle.shared, history: DefaultsPotHistoryStore(),
            rateReader: XoxnoRateClient(config: config)
        )
        _growModel = State(initialValue: grow)
        // Le total du Wallet compte les positions de Grow : chaque lecture du Wallet relit Grow avec elle.
        let wallet = WalletViewModel(dataSource: ChainWalletDataSource(
            session: session, chain: ChainWalletReader(config: config), oracle: ReflectorPriceOracle.shared,
            stablebondPrices: StablebondWalletPrices(config: config),
            positions: config.features.grow ? { await grow.refresh(); return grow.positions } : nil
        ), preferences: session.preferences)
        _walletModel = State(initialValue: wallet)
        _updatesModel = State(initialValue: UpdatesModel(session: session, service: UpdatesModel.liveService(config, main: session.wallet.account?.address)))
        // L’historique : téléphone + RPC du réseau de la session ; les cartes lues par le Wallet complètent celles du téléphone.
        _activityModel = State(initialValue: ActivityViewModel(source: ChainActivityDataSource(
            session: session, walletCards: { [weak wallet] in wallet?.cards ?? [] }
        )))
    }

    /// L'œil du Wallet (et de Grow) vaut pour tous les onglets ; les parcours qui font signer le remettent à `false`.
    var body: some View {
        tabs
            .environment(\.chimpHidesAmounts, session.preferences.hidesBalances)
            .environment(\.chimpPotRates, growModel.rates)
            // J2 : à l'ouverture de l'app (lancement ou retour), sur le Wallet seul, sans opération en attente.
            .task { checkNightOwl() }
            .task(id: session.wallet.account?.address) { await checkFeeAccount() }
            // Au retour d'un écran (un ajout de passkey, un envoi, Settings › Fee account) : le compte de frais a pu naître,
            // changer de passkey ou recevoir ses XLM, et le Wallet ne doit pas garder l'état d'avant.
            .onChange(of: walletPath.count) { old, new in if new < old { Task { await checkFeeAccount() } } }
            .task(id: feeAccount) {
                guard case .unfunded(let address) = feeAccount else { return }
                try? await SorobanClient(config: config).waitForFunds(address)
                if !Task.isCancelled { await checkFeeAccount() }
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { checkNightOwl() } }
            // Mises à jour des contrats : relues dès que le Wallet connaît (ou change) les wallets des cartes, annoncées une
            // fois par version de ChimpDAO.
            .task(id: walletModel.cards.compactMap(\.pocket)) { await loadUpdates() }
            .task(id: walletModel.cards.map(\.id)) { await loadCardArt() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await loadUpdates() } } }
            .chimpSheet(isPresented: $isShowingFeeSetup, height: 560, fitsContent: true) {
                FeeSetupSheet {
                    isShowingFeeSetup = false
                    Task { await setUpFeeAccount() }
                } onCreate: {
                    isShowingFeeSetup = false
                    addFeePasskey()
                } onLater: {
                    isShowingFeeSetup = false
                }
            }
            .chimpSheet(isPresented: $isShowingUpdateNotice, height: 560, fitsContent: true) {
                UpdateNoticeSheet(count: updatesModel.readyCount) {
                    isShowingUpdateNotice = false
                    if let row = updatesModel.rows.first(where: { $0.target != nil }) { walletPath.append(.update(row.address)) }
                } onLater: {
                    isShowingUpdateNotice = false
                    updatesModel.postpone()
                }
            }
    }

    /// Les dessins des cartes du compte : lus une fois chacun, avec les soldes. Une carte sans dessin en forme de carte
    /// garde sa couleur.
    private func loadCardArt() async {
        await cardArt.load(cards: walletModel.cards.compactMap { try? ChipPublicKey(Data(hex: $0.id) ?? Data()) })
    }

    /// Relit où en sont les contrats, puis annonce la mise à jour **une seule fois par version**, sur le Wallet seulement,
    /// sans opération en attente et sans rien d'autre d'ouvert : elle ne coupe jamais un parcours en cours.
    private func loadUpdates() async {
        await updatesModel.refresh(cards: walletModel.cards)
        if case .notSetUp = feeAccount { return }
        guard updatesModel.shouldAnnounce, selection == .wallet, walletPath.isEmpty, !isShowingUpdateNotice, !isShowingFeeSetup else { return }
        updatesModel.announced()
        isShowingUpdateNotice = true
    }

    private func checkNightOwl() {
        guard selection == .wallet, walletPath.isEmpty, session.wallet.pendingSend == nil else { return }
        walletModel.openedAt(.now)
    }

    @ViewBuilder
    private var tabs: some View {
        switch selection {
        case .wallet:
            NavigationStack(path: $walletPath) {
                WalletView(
                    model: walletModel, onSettings: settingsAction, onAction: openWalletAction,
                    onAddCard: { walletPath.append(.addCard) }, onOpenDrawer: { walletPath.append(.drawer($0)) },
                    onAddMoney: config.features.addMoney && config.integrations?.nearIntents != nil ? { walletPath.append(.addMoney) } : nil,
                    feeAccount: feeAccount,
                    onSetUpFees: { Task { await setUpFeeAccount() } },
                    onNewFeePasskey: addFeePasskey,
                    onRefillFees: refillFees,
                    onOtherFeePasskey: feeHasOtherPasskeys ? { Task { await useAnotherFeePasskey() } } : nil,
                    otherFeePasskeyNote: otherFeePasskeyNote
                )
                    .toolbar(.hidden, for: .navigationBar)
                    .withTabBar($selection)
                    .navigationDestination(for: WalletRoute.self) { route in
                        switch route {
                        case .receive(let drawerID):
                            ReceiveDestination(session: session, initialDrawerID: drawerID) {
                                walletPath.append(.addMoney)
                            }
                        case .addMoney:
                            AddMoneyView(
                                onBack: { if !walletPath.isEmpty { walletPath.removeLast() } },
                                onRozo: !config.features.addMoney || config.integrations?.rozo == nil || session.wallet.account == nil ? nil : { walletPath.append(.rozoTransfer) }
                            ) {
                                walletPath.append(.crossChainQuote)
                            }
                            .toolbar(.hidden, for: .navigationBar)
                        case .crossChainQuote:
                            // N1 : devis NEAR Intents seulement (aucun envoi), D4.
                            CrossChainQuoteDestination(config: config) { if !walletPath.isEmpty { walletPath.removeLast() } }
                        case .rozoTransfer:
                            // N2 : ROZO, intermédiaire de confiance (D4) ; l'arrivée apparaît ensuite dans l'Activity.
                            RozoTransferDestination(config: config, session: session, onBack: { if !walletPath.isEmpty { walletPath.removeLast() } }, onDone: closeFlow)
                        case .send(let drawerID):
                            // Le vrai envoi ; au retour, les soldes du Wallet sont relus. Un swap ou un dépôt en
                            // attente : son état d'abord (une seule opération à l'issue incertaine à la fois).
                            pendingFirst(onExit: closeFlow) {
                                SendFlowRoot(service: ChainSendService(session: session), fromDrawerID: drawerID, onExit: closeFlow)
                            }
                        case .move(let drawerID):
                            // E1 : le même parcours, entre ses propres tiroirs.
                            pendingFirst(onExit: closeFlow) {
                                SendFlowRoot(service: ChainSendService(session: session), kind: .move, fromDrawerID: drawerID, onExit: closeFlow)
                            }
                        case .swap(let drawerID):
                            // E3 : le vrai swap, dans le tiroir choisi d'avance ou dans Main. Un envoi en
                            // attente : E3f (« Check again » à la place du bouton).
                            pendingFirst(onExit: closeFlow) {
                                SwapFlowRoot(service: ChainSwapService(session: session), fromDrawerID: drawerID, onExit: closeFlow)
                            }
                        case .update(let address):
                            // Depuis la page du tiroir ou la pop-up ; au retour d'une mise à jour faite, chaque contrat est relu.
                            UpdateDestination(address: address, updates: updatesModel) { updated in
                                if !walletPath.isEmpty { walletPath.removeLast() }
                                if updated { Task { await updatesModel.refresh(cards: walletModel.cards) } }
                            }
                        case .code(let address):
                            CodeView(
                                address: address, updates: updatesModel,
                                refresh: { await updatesModel.refresh(cards: walletModel.cards) },
                                onUpdate: { walletPath.append(.update(address)) },
                                onBack: { if !walletPath.isEmpty { walletPath.removeLast() } }
                            )
                        case .prefilledSend(let prefill):
                            pendingFirst(onExit: closeFlow) {
                                SendFlowRoot(service: ChainSendService(session: session), prefill: prefill, onExit: closeFlow)
                            }
                        case .prefilledSwap(let prefill):
                            // Un swap pré-rempli depuis la page d'un pot (G2).
                            pendingFirst(onExit: closeFlow) {
                                SwapFlowRoot(service: ChainSwapService(session: session), prefill: prefill, onExit: closeFlow)
                            }
                        case .vault(let action, let drawerID):
                            // F3 / F7 : mettre ou retirer, depuis ce tiroir. Un envoi en attente : F3c.
                            pendingFirst(onExit: closeFlow) {
                                VaultFlowRoot(
                                    service: ChainVaultService(session: session), action: action, drawerID: drawerID,
                                    onSeePosition: showPositionFromWallet, onExit: closeFlow
                                )
                            }
                        case .pot(let address, let mark):
                            // G2 depuis une ligne « Growing » d'un tiroir.
                            walletPot(mark, address: address)
                        case .removeCard(let mode, let key):
                            // G6 / G7 : retirer une carte ou la déclarer perdue, depuis sa page (B3).
                            RemoveCardDestination(mode: mode, key: key, wallet: walletModel, session: session) { removed in
                                if removed {
                                    walletPath.removeAll()
                                    Task { await walletModel.refresh() }
                                    Task { await activityModel.refresh() }
                                } else if !walletPath.isEmpty {
                                    walletPath.removeLast()
                                }
                            } onAddCard: {
                                walletPath = [.addCard]
                            } onMoveFirst: {
                                walletPath.append(.move(key))
                            }
                        case .passkey(let mode):
                            // Ajouter une passkey à Main ou en retirer une, depuis sa page.
                            PasskeyChangeDestination(mode: mode, session: session) { _ in
                                if !walletPath.isEmpty { walletPath.removeLast() }
                            }
                        case .changePIN(let key):
                            // Changer le PIN d'une Infineon, depuis sa page (B3).
                            PINCardDestination(key: key, wallet: walletModel, session: session, onExit: {
                                if !walletPath.isEmpty { walletPath.removeLast() }
                            }) { ChangePINScreen(card: $0, onExit: $1) }
                        case .unlockCard(let key):
                            // Débloquer le PIN d'une Infineon, depuis sa page.
                            PINCardDestination(key: key, wallet: walletModel, session: session, onExit: {
                                if !walletPath.isEmpty { walletPath.removeLast() }
                            }) { UnlockCardScreen(card: $0, onExit: $1) }
                        case .drawer(let selection):
                            // B2 / B3 : le détail d'un tiroir, sur les soldes déjà lus par le Wallet.
                            DrawerDestination(
                                selection: selection, wallet: walletModel, grow: config.features.grow ? growModel : nil,
                                updates: updatesModel, session: session, actions: drawerActions
                            )
                        case .addCard:
                            // G1 → G3 : ajouter une carte au compte ; au retour, le Wallet relit ses cartes.
                            AddCardDestination(session: session) {
                                walletPath.removeAll()
                                Task { await walletModel.refresh() }
                            }
                        case .settings:
                            // I2 : au retour, le Wallet relit les noms et couleurs des cartes.
                            SettingsDestination(
                                session: session, walletCards: walletModel.cards, walletTotal: walletModel.content?.total,
                                config: config, onDeveloper: developerAction, feeAccount: feeAccount,
                                onFeeAccount: { walletPath.append(.feeAccount) }
                            ) {
                                walletPath.removeAll()
                                Task { await walletModel.refresh() }
                            }
                        case .feeAccount:
                            if let main = session.wallet.account?.address {
                                FeeAccountSettingsView(
                                    main: main, config: config, status: feeAccount, isBusy: isSettingUpFees,
                                    onSetUp: { Task { await setUpFeeAccount() } },
                                    onAnotherDevice: { Task { await setUpFeeAccount(anyDevice: true) } },
                                    onNewPasskey: addFeePasskey, onRefill: refillFees,
                                    onOtherPasskey: feeHasOtherPasskeys ? { Task { await useAnotherFeePasskey() } } : nil,
                                    otherPasskeyNote: otherFeePasskeyNote,
                                    onBack: { if !walletPath.isEmpty { walletPath.removeLast() } }
                                )
                                .toolbar(.hidden, for: .navigationBar)
                            }
                        }
                    }
                #if DESIGN_CATALOG
                    .navigationDestination(isPresented: $isShowingCatalog) {
                        DesignSystemCatalogView()
                    }
                #endif
            }
            // « See the receipt » d'Envoyer (C9) ouvre le reçu de l'Activity.
            .environment(activityModel)
        case .activity:
            NavigationStack {
                ActivityView(
                    model: activityModel, onPending: { isShowingPendingSend = true }, onSendPrefilled: { prefilledSend = $0 },
                    onSwapPrefilled: { prefilledSwap = $0 }, onPosition: showPositionInGrow
                )
                    .toolbar(.hidden, for: .navigationBar)
                    .withTabBar($selection)
                    .navigationDestination(isPresented: $isShowingPendingSend) {
                        // L'état de l'opération en attente (« Check again »), jamais une nouvelle : Swap, le vault ou Envoyer.
                        pendingFirst(onExit: closePendingFromActivity) {
                            SendFlowRoot(service: ChainSendService(session: session), onExit: closePendingFromActivity)
                        }
                    }
                    .navigationDestination(item: $prefilledSwap) { prefill in
                        let close = {
                            prefilledSwap = nil
                            refreshAll()
                        }
                        pendingFirst(onExit: close) {
                            SwapFlowRoot(service: ChainSwapService(session: session), prefill: prefill, onExit: close)
                        }
                    }
                    .navigationDestination(item: $prefilledSend) { prefill in
                        let close = {
                            prefilledSend = nil
                            refreshAll()
                        }
                        pendingFirst(onExit: close) {
                            SendFlowRoot(service: ChainSendService(session: session), prefill: prefill, onExit: close)
                        }
                    }
            }
            .environment(activityModel)
        case .grow:
            NavigationStack(path: $growPath) {
                GrowView(model: growModel, onToggleAmounts: { session.preferences.hidesBalances.toggle() }) { growPath.append($0) }
                    .toolbar(.hidden, for: .navigationBar)
                    .withTabBar($selection)
                    .navigationDestination(for: GrowRoute.self) { route in
                        growDestination(route)
                            .toolbar(.hidden, for: .navigationBar)
                    }
            }
            .environment(activityModel)
        }
    }

    // MARK: Grow

    /// F2, F6, F3 et F7 dans la pile de l'onglet Grow.
    @ViewBuilder
    private func growDestination(_ route: GrowRoute) -> some View {
        switch route {
        case .pot(let mark, let address):
            // G2 : la page d'un pot.
            PotView(
                model: growModel, mark: mark, drawerAddress: address, onBack: popGrow,
                onAdd: { growPath.append(Self.addRoute(mark, drawerID: $0)) },
                onTakeOut: { growPath.append(Self.takeOutRoute(mark, drawerID: $0)) },
                onSwap: { growPath.append(.swap($0)) }
            )
        case .deposit(let drawerID):
            pendingFirst(onExit: closeGrowFlow) {
                VaultFlowRoot(
                    service: ChainVaultService(session: session), action: .deposit, drawerID: drawerID,
                    onSeePosition: showPositionInGrow, onExit: closeGrowFlow
                )
            }
        case .withdraw(let drawerID):
            pendingFirst(onExit: closeGrowFlow) {
                VaultFlowRoot(
                    service: ChainVaultService(session: session), action: .withdraw, drawerID: drawerID,
                    onSeePosition: showPositionInGrow, onExit: closeGrowFlow
                )
            }
        case .swap(let prefill):
            // « Get some », « Get more », « Swap back » (F9, F10) : la paire seule, montant vide.
            pendingFirst(onExit: closeGrowFlow) {
                SwapFlowRoot(service: ChainSwapService(session: session), prefill: prefill, onExit: closeGrowFlow)
            }
        case .lendingDeposit(let mark, let drawerID):
            pendingFirst(onExit: closeGrowFlow) {
                VaultFlowRoot(
                    service: ChainLendingService(session: session, mark: mark), action: .deposit,
                    drawerID: drawerID, onSeePosition: { showPotInGrow(mark, address: $0) }, onExit: closeGrowFlow
                )
            }
        case .lendingWithdraw(let mark, let drawerID):
            pendingFirst(onExit: closeGrowFlow) {
                VaultFlowRoot(
                    service: ChainLendingService(session: session, mark: mark), action: .withdraw,
                    drawerID: drawerID, onSeePosition: { showPotInGrow(mark, address: $0) }, onExit: closeGrowFlow
                )
            }
        case .sentoraDeposit(let drawerID):
            pendingFirst(onExit: closeGrowFlow) {
                VaultFlowRoot(
                    service: ChainSentoraService(session: session), action: .deposit, drawerID: drawerID,
                    onSeePosition: { showPotInGrow(.sentora, address: $0) }, onExit: closeGrowFlow
                )
            }
        case .sentoraWithdraw(let drawerID):
            pendingFirst(onExit: closeGrowFlow) {
                VaultFlowRoot(
                    service: ChainSentoraService(session: session), action: .withdraw, drawerID: drawerID,
                    onSeePosition: { showPotInGrow(.sentora, address: $0) }, onExit: closeGrowFlow
                )
            }
        case .solvDeposit(let drawerID):
            pendingFirst(onExit: closeGrowFlow) {
                VaultFlowRoot(
                    service: ChainSolvService(session: session), action: .deposit, drawerID: drawerID,
                    onSeePosition: { showPotInGrow(.solv, address: $0) }, onExit: closeGrowFlow
                )
            }
        }
    }

    /// « Add » sur la page d'un pot : le dépôt de son protocole.
    static func addRoute(_ mark: ChimpPotProtocol, drawerID: String) -> GrowRoute {
        switch mark {
        case .xoxno, .xoxnoXLM: .lendingDeposit(mark, drawerID: drawerID)
        case .sentora: .sentoraDeposit(drawerID: drawerID)
        case .solv: .solvDeposit(drawerID: drawerID)
        default: .deposit(drawerID: drawerID)
        }
    }

    /// « Take out » sur la page d'un pot : le retrait de son protocole.
    static func takeOutRoute(_ mark: ChimpPotProtocol, drawerID: String) -> GrowRoute {
        switch mark {
        case .xoxno, .xoxnoXLM: .lendingWithdraw(mark, drawerID: drawerID)
        case .sentora: .sentoraWithdraw(drawerID: drawerID)
        default: .withdraw(drawerID: drawerID)
        }
    }

    /// « See my position » : la page du pot de ce protocole dans l'onglet Grow, positions relues.
    private func showPotInGrow(_ mark: ChimpPotProtocol, address: String) {
        refreshAll()
        guard config.features.grow else { return }
        growPath = [.pot(mark, drawerAddress: address)]
        selection = .grow
    }

    /// La tuile Grow d'un tiroir : l'onglet Grow, ce tiroir choisi (ses pots et « Plant something else »).
    private func showDrawerInGrow(_ drawerID: String) {
        growModel.selectedDrawerID = drawerID
        growPath.removeAll()
        selection = .grow
    }

    /// G2 ouvert depuis la page d'un tiroir (Wallet) : ses parcours restent dans la pile du Wallet.
    private func walletPot(_ mark: ChimpPotProtocol, address: String) -> some View {
        PotView(
            model: growModel, mark: mark, drawerAddress: address, onBack: { if !walletPath.isEmpty { walletPath.removeLast() } },
            onAdd: { walletPath.append(.vault(.deposit, drawerID: $0)) },
            onTakeOut: { walletPath.append(.vault(.withdraw, drawerID: $0)) },
            onSwap: { walletPath.append(.prefilledSwap($0)) }
        )
        .toolbar(.hidden, for: .navigationBar)
    }

    private func popGrow() {
        if !growPath.isEmpty { growPath.removeLast() }
    }

    /// Fin d'un parcours du vault ouvert dans Grow : retour à l'écran d'où il est parti ; tout est relu.
    private func closeGrowFlow() {
        popGrow()
        refreshAll()
    }

    /// « See my position » (F5, reçu) : F6 du tiroir dans l'onglet Grow, positions relues.
    private func showPositionInGrow(_ address: String) {
        refreshAll()
        guard config.features.grow else { return }
        growPath = [.pot(.defindex, drawerAddress: address)]
        selection = .grow
    }

    /// « See my position » (F5) d'un parcours ouvert depuis le Wallet : F6, à la place du parcours.
    private func showPositionFromWallet(_ address: String) {
        if let index = walletPath.lastIndex(where: { if case .drawer = $0 { true } else { false } }) {
            walletPath.removeSubrange((index + 1)...)
        } else {
            walletPath.removeAll()
        }
        refreshAll()
        walletPath.append(.pot(address, .defindex))
    }

    private func closePendingFromActivity() {
        isShowingPendingSend = false
        refreshAll()
    }

    private func refreshAll() {
        Task { await walletModel.refresh() }
        Task { await checkFeeAccount() }
        Task { await activityModel.refresh() }
        // Grow éteint sur ce réseau : rien à relire (aucun écran ne le montre).
        if config.features.grow { Task { await growModel.refresh() } }
    }

    /// Le compte de frais connu de ce téléphone (aucune passkey demandée) : l'excédent part au Main s'il y en a, puis son
    /// état pour le bandeau. Un renvoi raté sera retenté au prochain rafraîchissement ; une lecture ratée garde l'état.
    private func checkFeeAccount() async {
        guard let main = session.wallet.account?.address else {
            feeAccount = nil
            return
        }
        let client = SorobanClient(config: config)
        // La passkey qui le déverrouille, notée mais pas encore sur le Main : une réinstallation perdrait ce compte.
        var addingItsPasskey = false
        if let note = session.passkeyToAdd, note.account == main, note.paysFees == true {
            let listed = try? await ChimpAccountClient(client: client, config: config).listedPasskeys(account: main)
            addingItsPasskey = listed?.contains { $0.publicKey == note.publicKey } == false
        }
        guard let fee = FeeAccounts.live(config).known(for: main), !addingItsPasskey else {
            // Un rafraîchissement garde le problème montré (et son « Make a passkey on this iPhone »).
            if case .notSetUp = feeAccount {} else { feeAccount = .notSetUp(problem: nil) }
            if feeSetupAnnouncedFor != main, selection == .wallet, walletPath.isEmpty, !isShowingUpdateNotice {
                feeSetupAnnouncedFor = main
                isShowingFeeSetup = true
            }
            return
        }
        if (try? await client.sweep(fee, to: main)) != nil { await walletModel.refresh() }
        do {
            feeAccount = try await client.feeAccountState(fee.address).map(FeeAccountStatus.funded) ?? .unfunded(fee.address)
        } catch {
            // Lecture ratée (réseau) : l'état affiché reste.
        }
        if case .unfunded = feeAccount {
            let mine = FeeKeyStore.credential(for: main)
            let listed = (try? await ChimpAccountClient(client: client, config: config).listedPasskeys(account: main)) ?? []
            feeHasOtherPasskeys = listed.contains { $0.credentialID != mine }
        } else {
            feeHasOtherPasskeys = false
        }
    }

    /// `FeeAccounts.useAnotherPasskey` ; sans compte de frais derrière cette autre passkey, rien ne change, et on le dit.
    private func useAnotherFeePasskey() async {
        guard let main = session.wallet.account?.address else { return }
        otherFeePasskeyNote = nil
        do {
            guard try await FeeAccounts.live(config).useAnotherPasskey(for: main) else {
                otherFeePasskeyNote = String(localized: "That passkey's fee account is empty too. Send \(FeeAccount.activationXLM) XLM to the address above.")
                return
            }
            await checkFeeAccount()
        } catch let error as PasskeyError where error.fault == .cancelled {
            return
        } catch {
            otherFeePasskeyNote = error.localizedDescription
        }
    }

    /// Une passkey neuve sur cet iPhone, qui vient avec son propre compte de frais : l'ajout ne redemande pas celles du Main.
    private func addFeePasskey() {
        if let main = session.wallet.account?.address { FeeAccounts.unlockFailed.insert(main) }
        walletPath.append(.passkey(.add))
    }

    private func refillFees(_ state: FeeAccountState) {
        walletPath.append(.prefilledSend(SendPrefill(
            address: state.address, asset: SendAsset(code: "XLM"), amount: Decimal(state.refill) / 10_000_000, origin: .feeRefill
        )))
    }

    /// « Set up » : une passkey du Main déjà sur cet iPhone (Face ID) déverrouille son compte de frais. Sinon (aucune ici,
    /// aucune listée, ou aucune qui rende de PRF), l'ajout d'une passkey ici, qui le déverrouille et paie son propre
    /// ajout, sans passer par la feuille « un appareil proche ». `anyDevice` (Settings › Fee account) : la feuille complète, pour une passkey
    /// du Main qui n'est que sur un autre appareil.
    private func setUpFeeAccount(anyDevice: Bool = false) async {
        guard let main = session.wallet.account?.address, !isSettingUpFees else { return }
        isSettingUpFees = true
        defer { isSettingUpFees = false }
        // La passkey qui déverrouille ce compte de frais attend encore d'être sur le Main : finir son ajout.
        if let note = session.passkeyToAdd, note.account == main, note.paysFees == true {
            walletPath.append(.passkey(.add))
            return
        }
        do {
            if try await ChimpAccountClient(client: SorobanClient(config: config), config: config).listedPasskeys(account: main).isEmpty {
                walletPath.append(.passkey(.add))
                return
            }
            let fees = FeeAccounts.live(config)
            if anyDevice {
                let assertion = try await fees.unlock(main).assertion
                _ = try fees.remember(prf: assertion.prfOutput, credential: assertion.credentialID, for: main)
            } else {
                _ = try await fees.payer(for: main)
            }
        } catch FeeAccountError.noPRF {
            // Cette passkey ne déverrouille rien : l'ajout en fait une neuve plutôt que de la redemander.
            addFeePasskey()
            return
        } catch let error as PasskeyError where error.fault == .notHere {
            // Aucune passkey du Main sur cet iPhone, ou la feuille fermée (iOS rend la même erreur) : l'ajout redemande
            // d'abord une passkey d'ici, puis en crée une. Sans `unlockFailed`, une feuille fermée par erreur se rattrape.
            walletPath.append(.passkey(.add))
            return
        } catch let error as PasskeyError where error.fault == .cancelled {
            return
        } catch {
            feeAccount = .notSetUp(problem: error.localizedDescription)
            return
        }
        await checkFeeAccount()
    }

    /// Une opération signée attend son issue : son propre parcours d'abord (une seule à la fois, et chaque parcours
    /// note sa propre ligne d'historique) : un swap dans Swap, une opération du vault dans le vault. Sinon `content`
    /// (qui, devant un envoi en attente, montre son propre « Check it first »).
    @ViewBuilder
    private func pendingFirst(onExit: @escaping () -> Void, @ViewBuilder content: () -> some View) -> some View {
        Group {
            if hasPendingVault {
                VaultFlowRoot(
                    service: ChainVaultService(session: session), action: .deposit,
                    onSeePosition: showPositionInGrow, onExit: onExit
                )
            } else if hasPendingSwap {
                SwapFlowRoot(service: ChainSwapService(session: session), onExit: onExit)
            } else {
                content()
            }
        }
        // dans un parcours qui fait signer, les montants restent visibles même si l'œil est fermé.
        .chimpShowsAmounts()
    }

    private func openWalletAction(_ action: WalletAction) {
        switch action {
        case .receive:
            walletPath.append(.receive(nil))
        case .send:
            walletPath.append(.send(nil))
        case .move:
            walletPath.append(.move(nil))
        case .swap:
            walletPath.append(.swap(nil))
        }
    }

    /// Une opération signée attend son issue, et c'est un swap : Envoyer et Move ouvrent son état.
    private var hasPendingSwap: Bool { session.wallet.pendingSend?.swap != nil }

    /// Une opération signée attend son issue, et c'est un dépôt ou un retrait du vault.
    private var hasPendingVault: Bool { session.wallet.pendingSend?.vault != nil }

    /// Fin d'un parcours (Send, Move…) : retour à la page du tiroir d'où il est parti, sinon au Wallet ; soldes et
    /// historique relus.
    private func closeFlow() {
        if let index = walletPath.lastIndex(where: { if case .drawer = $0 { true } else { false } }) {
            walletPath.removeSubrange((index + 1)...)
        } else {
            walletPath.removeAll()
        }
        refreshAll()
    }

    /// Actions de la page d'un tiroir (B1) : chacune part de ce tiroir.
    private var drawerActions: DrawerDetailActions {
        DrawerDetailActions(
            onBack: {
                if !walletPath.isEmpty { walletPath.removeLast() }
            },
            onSend: { walletPath.append(.send($0)) },
            onMove: { walletPath.append(.move($0)) },
            onSwap: { walletPath.append(.swap($0)) },
            onChangePIN: { walletPath.append(.changePIN($0)) },
            onUnlock: { walletPath.append(.unlockCard($0)) },
            onRemove: { walletPath.append(.removeCard($0, $1)) },
            onAddCard: { walletPath = [.addCard] },
            onGrow: showDrawerInGrow,
            onPosition: { walletPath.append(.pot($1, $0)) },
            onSavings: { address, code in walletPath.append(.pot(address, ChimpPotProtocol.savings(code: code) ?? .etherfuse)) },
            onAddPasskey: { walletPath.append(.passkey(.add)) },
            onRemovePasskey: { walletPath.append(.passkey(.remove(publicKey: $0))) },
            onUpdate: { walletPath.append(.update($0)) },
            onCode: { walletPath.append(.code($0)) }
        )
    }

    /// Roue dentée : les réglages (I2).
    private var settingsAction: (() -> Void)? {
        { walletPath.append(.settings) }
    }

    /// Réglages, section « Developer » (Debug et Testing seulement) : le catalogue et le mode admin.
    private var developerAction: (() -> Void)? {
        #if DESIGN_CATALOG
        return { isShowingCatalog = true }
        #else
        return nil
        #endif
    }
}

/// Écrans qu'on peut pousser depuis le Wallet.
enum WalletRoute: Hashable {
    /// Recevoir, sur un tiroir choisi d'avance (identifiant) ou sur Main.
    case receive(String?)
    /// Envoyer, depuis un tiroir choisi d'avance ou depuis Main.
    case send(String?)
    /// Move, depuis un tiroir choisi d'avance ou depuis Main.
    case move(String?)
    /// Swap (E3), dans un tiroir choisi d'avance ou dans Main.
    case swap(String?)
    /// Un swap pré-rempli (page d'un pot, G2).
    case prefilledSwap(SwapPrefill)
    /// Un envoi pré-rempli : la recharge du compte de frais.
    case prefilledSend(SendPrefill)
    case settings
    /// Settings › Fee account.
    case feeAccount
    /// La mise à jour du contrat de cette adresse (Main ou le wallet d'une carte), depuis la page de son tiroir.
    case update(String)
    /// La page « Code » du contrat de cette adresse.
    case code(String)
    case addCard
    case drawer(DrawerSelection)
    /// G6 (retirer) ou G7 (carte perdue), pour la carte de cette clé.
    case removeCard(RemoveCardModel.Mode, String)
    /// Changer le PIN de la carte de cette clé.
    case changePIN(String)
    /// Débloquer le PIN de la carte de cette clé.
    case unlockCard(String)
    /// Ajouter une passkey à Main, ou en retirer une.
    case passkey(PasskeyChangeModel.Mode)
    /// F3 (mettre) ou F7 (retirer), depuis ce tiroir (identifiant).
    case vault(VaultAction, drawerID: String?)
    /// G2 : un pot de ce tiroir (adresse) : vault, prêt, CETES…
    case pot(String, ChimpPotProtocol)
    /// « Add money » (D4).
    case addMoney
    /// N1 : devis NEAR Intents (« From another chain »).
    case crossChainQuote
    /// N2 : « From Base · via ROZO ».
    case rozoTransfer
}

/// Recevoir (D1) poussé depuis le Wallet : un ViewModel neuf à chaque ouverture, gardé tant que l'écran est affiché.
private struct ReceiveDestination: View {
    @State private var model: ReceiveViewModel
    let onAddMoney: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(session: AppSession, initialDrawerID: String? = nil, onAddMoney: (() -> Void)? = nil) {
        _model = State(initialValue: ReceiveViewModel(dataSource: LocalReceiveDataSource(session: session), initialDrawerID: initialDrawerID))
        self.onAddMoney = session.config.features.addMoney && session.config.integrations?.nearIntents != nil ? onAddMoney : nil
    }

    var body: some View {
        ReceiveView(model: model, onBack: { dismiss() }, onAddMoney: onAddMoney)
            .toolbar(.hidden, for: .navigationBar)
    }
}

/// N1 : un ViewModel neuf à chaque ouverture, sur l'API 1Click (devis à blanc, sans clé).
private struct CrossChainQuoteDestination: View {
    @State private var model: CrossChainQuoteModel?
    let onBack: () -> Void

    init(config: ChimpNetworkConfig, onBack: @escaping () -> Void) {
        _model = State(initialValue: config.integrations?.nearIntents.map { nearIntents in
            CrossChainQuoteModel(
                client: OneClickClient(api: nearIntents.api, refundAccount: nearIntents.refundAccount),
                recipient: nearIntents.quoteRecipient
            )
        })
        self.onBack = onBack
    }

    var body: some View {
        Group {
            if let model {
                CrossChainQuoteView(model: model, onBack: onBack)
            } else {
                Color(.chimpBackground).onAppear(perform: onBack)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .chimpShowsAmounts()
    }
}

/// N2 : un ViewModel neuf à chaque ouverture, vers le Main du compte, sur l'API de ROZO (sans clé).
private struct RozoTransferDestination: View {
    @State private var model: RozoTransferModel?
    let config: ChimpNetworkConfig
    let onBack: () -> Void
    let onDone: () -> Void

    init(config: ChimpNetworkConfig, session: AppSession, onBack: @escaping () -> Void, onDone: @escaping () -> Void) {
        _model = State(initialValue: (config.integrations?.rozo).flatMap { rozo in
            session.wallet.account.flatMap { account in
                // Revue de sécurité F6 : l'arrivée est vérifiée sur Stellar (SAC USDC de Config/, payeurs ROZO de Config/).
                ((try? SACClient.stellarAssets(config: config)) ?? []).first { $0.code == "USDC" }.map { usdc in
                    RozoTransferModel(
                        client: RozoClient(config: rozo),
                        verifier: StellarRozoPayoutVerifier(events: SorobanClient(config: config), usdc: usdc.contract, payoutAccounts: rozo.payoutAccounts),
                        config: rozo, recipient: account.address
                    )
                }
            }
        })
        self.config = config
        self.onBack = onBack
        self.onDone = onDone
    }

    var body: some View {
        Group {
            if let model {
                RozoTransferView(model: model, explorerURL: config.explorerURL(transactionHash:), onBack: onBack, onDone: onDone)
            } else {
                Color(.chimpBackground).onAppear(perform: onBack)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .chimpShowsAmounts()
    }
}

/// Page d'un tiroir (B1) : un ViewModel neuf à chaque ouverture, sur les soldes du Wallet.
private struct DrawerDestination: View {
    @State private var model: DrawerDetailModel
    /// `nil` quand Grow est éteint sur ce réseau : ni tuile « GROWING » ni bouton « Grow ».
    let grow: GrowModel?
    let updates: UpdatesModel
    let actions: DrawerDetailActions

    init(
        selection: DrawerSelection, wallet: WalletViewModel, grow: GrowModel?, updates: UpdatesModel, session: AppSession,
        actions: DrawerDetailActions
    ) {
        _model = State(initialValue: DrawerDetailModel(selection: selection, wallet: wallet, session: session))
        self.grow = grow
        self.updates = updates
        self.actions = actions
    }

    var body: some View {
        DrawerDetailView(model: model, actions: actions, grow: grow, updates: updates)
            .toolbar(.hidden, for: .navigationBar)
    }
}

/// Retirer une carte (G6) ou la déclarer perdue (G7) : un ViewModel neuf à chaque ouverture, sur les montants lus par
/// le Wallet. Carte que le Wallet ne connaît plus : rien (retour).
private struct RemoveCardDestination: View {
    @State private var model: RemoveCardModel?
    let onExit: (Bool) -> Void
    let onAddCard: () -> Void
    let onMoveFirst: () -> Void

    init(mode: RemoveCardModel.Mode, key: String, wallet: WalletViewModel, session: AppSession,
         onExit: @escaping (Bool) -> Void, onAddCard: @escaping () -> Void, onMoveFirst: @escaping () -> Void) {
        let drawer = DrawerDetailModel(selection: .card(key), wallet: wallet, session: session)
        _model = State(initialValue: zip2(drawer.removalTarget, session.wallet.account?.address).map { target, account in
            RemoveCardModel.live(mode: mode, account: account, target: target, members: drawer.memberKeys, session: session)
        })
        self.onExit = onExit
        self.onAddCard = onAddCard
        self.onMoveFirst = onMoveFirst
    }

    var body: some View {
        Group {
            if let model {
                RemoveCardFlowView(model: model, onExit: onExit, onAddCard: onAddCard, onMoveFirst: onMoveFirst)
            } else {
                ChimpySays(text: "This card isn't on your account anymore.", pose: .crawl)
                    .padding(ChimpSpacing.xxl)
                    .onAppear { onExit(false) }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        // ce que le retrait fait de l'argent de la carte reste lisible, même si l'œil est fermé.
        .chimpShowsAmounts()
    }
}

/// Un écran du PIN d'une carte (changer, débloquer), depuis sa page. Carte inconnue ou DUOX : rien (retour).
private struct PINCardDestination<Content: View>: View {
    let card: PINCard?
    let onExit: () -> Void
    let content: (PINCard, @escaping () -> Void) -> Content

    init(key: String, wallet: WalletViewModel, session: AppSession, onExit: @escaping () -> Void, @ViewBuilder content: @escaping (PINCard, @escaping () -> Void) -> Content) {
        card = DrawerDetailModel(selection: .card(key), wallet: wallet, session: session).pinCard
        self.onExit = onExit
        self.content = content
    }

    var body: some View {
        if let card {
            content(card, onExit)
        } else {
            Color(.chimpBackground).onAppear(perform: onExit)
        }
    }
}

private func zip2<A, B>(_ a: A?, _ b: B?) -> (A, B)? {
    guard let a, let b else { return nil }
    return (a, b)
}

/// Ajouter une carte (G1 → G3) : un ViewModel neuf à chaque ouverture, sur la vraie carte et le testnet. Sur un appareil
/// sans NFC (simulateur), les builds Debug et Testing prennent une carte et une chaîne factices.
/// Ajouter ou retirer une passkey de Main : un ViewModel neuf à chaque ouverture.
private struct PasskeyChangeDestination: View {
    @State private var model: PasskeyChangeModel?
    let onExit: (Bool) -> Void

    init(mode: PasskeyChangeModel.Mode, session: AppSession, onExit: @escaping (Bool) -> Void) {
        _model = State(initialValue: session.wallet.account.map { PasskeyChangeModel.live(mode: mode, account: $0.address, session: session) })
        self.onExit = onExit
    }

    var body: some View {
        Group {
            if let model {
                PasskeyChangeFlowView(model: model, onExit: onExit)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct AddCardDestination: View {
    @State private var model: AddCardModel?
    let onExit: () -> Void

    init(session: AppSession, onExit: @escaping () -> Void) {
        _model = State(initialValue: session.wallet.account.map { AddCardModel.live(account: $0.address, session: session) })
        self.onExit = onExit
    }

    var body: some View {
        Group {
            if let model {
                AddCardFlowView(model: model, onExit: onExit)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}

/// Réglages (I2) poussés depuis le Wallet : un ViewModel neuf à chaque ouverture.
private struct SettingsDestination: View {
    @State private var model: SettingsModel
    let onDeveloper: (() -> Void)?
    let onExit: () -> Void

    let feeAccount: FeeAccountStatus?
    let onFeeAccount: () -> Void

    init(
        session: AppSession, walletCards: [CardBalance], walletTotal: String?, config: ChimpNetworkConfig,
        onDeveloper: (() -> Void)?, feeAccount: FeeAccountStatus?, onFeeAccount: @escaping () -> Void, onExit: @escaping () -> Void
    ) {
        let summaries = ChainAccountSummaryReader(wallet: ChainWalletDataSource(
            session: session, chain: ChainWalletReader(config: config), oracle: ReflectorPriceOracle.shared,
            stablebondPrices: StablebondWalletPrices(config: config)
        ))
        _model = State(initialValue: SettingsModel(
            session: session, walletCards: walletCards, walletTotal: walletTotal, summaries: summaries
        ))
        self.onDeveloper = onDeveloper
        self.feeAccount = feeAccount
        self.onFeeAccount = onFeeAccount
        self.onExit = onExit
    }

    var body: some View {
        SettingsView(model: model, onBack: onExit, onDeveloper: onDeveloper, feeAccount: feeAccount, onFeeAccount: onFeeAccount)
            .toolbar(.hidden, for: .navigationBar)
    }
}

private extension View {
    /// Pose la barre d'onglets en bas de l'écran racine d'un onglet ; le contenu défilant en tient compte.
    func withTabBar(_ selection: Binding<ChimpTab>) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            ChimpTabBar(selection: selection)
        }
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
#Preview {
    MainTabView(
        session: AppSession(store: InMemoryLocalWalletStore(), config: .testnet),
        cardArt: CardArtStore(reader: MockCardArtReader())
    )
}
#endif
