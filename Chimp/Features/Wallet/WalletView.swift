import SwiftUI

/// Écran Wallet (B1) : total, tuiles d'action, Main, cartes. Uniquement des composants du design system.
///
/// États : chargement (squelette), soldes, solde à zéro, aucune carte, erreur réseau
/// (sans données : message + « Try again » ; avec des soldes plus anciens : bandeau + « Retry »).
struct WalletView: View {
    /// Swap éteint sur ce réseau : pas de tuile.
    @Environment(\.chimpFeatures) private var features
    /// Testnet : bandeau permanent « TESTNET » (l'app publique sur l'App Store).
    @Environment(\.chimpNetwork) private var network
    @Environment(\.openURL) private var openURL
    @Environment(AppSession.self) private var session: AppSession?
    /// Fichiers de l'autre réseau, pour le rappel des cartes absentes de ce compte (demande de Barth du
    /// 2026-12-08). Lus une fois à l'ouverture ; la comparaison se fait avec les cartes de la chaîne.
    @State private var otherNetworkWallets: [LocalWallet] = []
    let model: WalletViewModel
    /// Roue dentée affichée seulement si une action est fournie.
    var onSettings: (() -> Void)?
    /// Tuile d'action touchée (Send, Receive…) : la navigation est décidée par la coque (`MainTabView`).
    var onAction: (WalletAction) -> Void = { _ in }
    /// « + Add » (G1) : ajouter une carte au compte.
    var onAddCard: () -> Void = {}
    /// Main ou une carte touchée : son détail (B2, B3).
    var onOpenDrawer: (DrawerSelection) -> Void = { _ in }
    /// « Add money » (D4, sans maquette) : affiché seulement si une action est fournie.
    var onAddMoney: (() -> Void)?

    /// J2, J3 : seulement quand le Wallet lui-même est à l'écran, jamais par-dessus un autre écran.
    @State private var isVisible = false


    var body: some View {
        // Le défilement passe sous la barre d'état : l'en-tête comble lui-même la zone sûre du haut,
        // pour que son fond et son motif montent sans coupure (voir ChimpBalanceHeader).
        GeometryReader { proxy in
            scrollView(topSafeArea: proxy.safeAreaInsets.top)
        }
        .background(Color(.chimpBackground))
        .task { await model.loadIfNeeded() }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .fullScreenCover(item: Binding(
            get: { isVisible ? model.celebration : nil },
            set: { if $0 == nil { model.dismissCelebration() } }
        )) { egg in
            ChimpEasterEggView(egg: egg) { model.dismissCelebration() }
        }
    }

    private func scrollView(topSafeArea: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                header(topSafeArea: topSafeArea)
                VStack(alignment: .leading, spacing: 0) {
                    switch model.phase {
                    case .failed:
                        failure
                    case .loading, .loaded:
                        balances(model.displayedContent ?? .placeholder)
                            .redacted(reason: model.content == nil ? .placeholder : [])
                            .accessibilityHidden(model.content == nil)
                    }
                }
                .padding(.horizontal, ChimpSpacing.screenMargin)
                .padding(.top, ChimpSpacing.l)
                .padding(.bottom, ChimpSpacing.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.chimpBackground))
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .refreshable {
            // Tirer pour rafraîchir : on secoue la branche.
            ChimpSoundPlayer.shared.play(.branch)
            await model.pullToRefresh()
        }
        // Tiré vers le bas, le haut de l'écran garde la couleur et le motif de l'en-tête (retour de Barth, 2026-10-02).
        .chimpPullBackground(Color(.chimpHeader))
        .ignoresSafeArea(edges: .top)
    }

    // MARK: En-tête

    private func header(topSafeArea: CGFloat) -> some View {
        let content = model.displayedContent
        return ChimpBalanceHeader(
            firstName: model.firstName,
            label: "Your whole banana pile",
            total: content?.total ?? "—",
            change: content?.weeklyChange.map { "\($0) this week" },
            onSettings: onSettings,
            topSafeArea: topSafeArea,
            isHidingAmounts: model.hidesBalances,
            onToggleAmounts: model.toggleBalancesHidden,
            isUpdating: model.isUpdatingStoredData
        )
        .redacted(reason: model.phase == .loading ? .placeholder : [])
    }

    // MARK: Soldes

    private func balances(_ content: WalletContent) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if network == .testnet {
                ChimpTestnetBanner()
                    // Lisible même pendant le chargement (le reste est en squelette).
                    .unredacted()
                    .padding(.bottom, ChimpSpacing.l)
            }
            if let problem = model.securityProblem {
                ChimpNoticeBanner(text: LocalizedStringKey(problem), marker: .error)
                    .padding(.bottom, ChimpSpacing.m)
            } else if model.isShowingStaleData {
                ChimpNoticeBanner(
                    text: "Couldn't refresh. Balances from \(content.updatedAt.formatted(date: .omitted, time: .shortened)).",
                    marker: .error
                ) {
                    ChimpPillButton("Retry") {
                        Task { await model.refresh() }
                    }
                }
                .padding(.bottom, ChimpSpacing.l)
            }

            if content.isShowingAssetAmounts {
                // État absent de la maquette (décision du 2026-09-29) : pas de total partiel en dollars.
                ChimpNoticeBanner(text: "Prices are unavailable right now, so amounts are shown per asset.")
                    .padding(.bottom, ChimpSpacing.l)
            }

            HStack(spacing: ChimpSize.keypadSpacing) {
                ForEach(model.availableActions.filter { $0 != .swap || features.swap }) { action in
                    ChimpActionTile(
                        title: action.title,
                        systemImage: action.systemImage,
                        isPrimary: action == .send
                    ) {
                        onAction(action)
                    }
                    .disabled(!model.isEnabled(action))
                }
            }

            if let onAddMoney {
                ChimpNavigationRow(title: "Add money", subtitle: "From another chain", action: onAddMoney)
                    .padding(.top, ChimpSpacing.m)
            }

            if content.isZeroBalance {
                ChimpySays(text: "Your jungle is empty. Tap Receive to get your first bananas.", pose: .wave)
                    .padding(.top, ChimpSpacing.l)
            }

            ChimpDrawerCard(
                label: "Main",
                amount: content.mainAmount,
                ready: content.mainReady,
                growing: content.mainGrowing
            ) {
                if model.content != nil { onOpenDrawer(.main) }
            }
            .chimpCascadeAppear(index: 0)
            .padding(.top, ChimpSpacing.l)

            HStack(alignment: .firstTextBaseline) {
                Text("My cards")
                    .chimpFont(.displayS)
                    .foregroundStyle(.chimpTextPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                ChimpPillButton("+ Add", action: onAddCard)
                    .disabled(model.phase != .loaded)
            }
            .padding(.top, ChimpSpacing.xl)

            cards(content.cards, perAsset: content.isShowingAssetAmounts)
                .padding(.top, 11)
            // Sur les cartes de la chaîne seulement, jamais sur le gabarit de chargement.
            if model.content != nil {
                missingCardsReminder(CrossNetworkAccountFinder.cardsMissing(
                    from: content.cards.map(\.id), others: otherNetworkWallets
                ))
            }
        }
        .task {
            guard let session else { return }
            otherNetworkWallets = CrossNetworkAccountFinder.otherNetworkWallets(besides: session.network)
        }
    }

    /// « Ta carte X n'est pas sur ce compte » : un rappel, pas une action automatique. Raccorder une
    /// carte demande deux signatures sur la chaîne, donc ça passe par le parcours « + Add » habituel.
    /// Le réseau est nommé : sans lui, « 2 de tes cartes » se lit comme deux cartes de ce compte.
    @ViewBuilder
    private func missingCardsReminder(_ missingCards: [SavedCard]) -> some View {
        let other = (network == .mainnet ? StellarNetwork.testnet : .mainnet).shortName
        if !missingCards.isEmpty {
            Button(action: onAddCard) {
                HStack(spacing: ChimpSpacing.m) {
                    Image(systemName: "creditcard.fill")
                        .foregroundStyle(.chimpAccent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(missingCards.count == 1
                            ? "\(missingCards[0].name ?? String(localized: "Your card")) from \(other) isn't on this account"
                            : "\(missingCards.count) of your \(other) cards aren't on this account")
                            .chimpFont(.rowTitle)
                            .foregroundStyle(.chimpTextPrimary)
                        Text("Tap + Add to put it here too.")
                            .chimpFont(.caption)
                            .foregroundStyle(.chimpTextSecondary)
                    }
                    Spacer()
                }
                .padding(ChimpSpacing.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    RoundedRectangle(cornerRadius: ChimpRadius.panel)
                        .fill(Color(.chimpSurface))
                }
            }
            .buttonStyle(.plain)
            .padding(.top, ChimpSpacing.m)
        }
    }

    /// Place vide à la forme d'une carte, dernière case de la grille, qui mène à la boutique du site.
    /// Toujours là, cartes ou pas : on peut vouloir une carte de plus à tout moment (Pamphile,
    /// 2026-12-11), et un compte ouvert par passkey n'en a aucune.
    private var buyCardSlot: some View {
        Button {
            openURL(ChimpNetworkConfig.cardShopURL)
        } label: {
            // Même gabarit que `ChimpCard` : la case prend sa taille de la grille, pas de son
            // contenu, sinon elle ne s'aligne pas sur la carte voisine. Deux éléments y tiennent,
            // trois s'y écrasaient contre les pointillés ; le pointillé dit déjà qu'il n'y a pas de carte.
            Color.clear
                .aspectRatio(ChimpSize.cardAspectRatio, contentMode: .fit)
                .overlay {
                    VStack(spacing: ChimpSpacing.xs) {
                        Image(systemName: "cart.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.chimpAccent)
                        Text("Buy a card")
                            .chimpFont(.buttonSecondary)
                            .foregroundStyle(.chimpTextPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, ChimpSpacing.m)
                }
                .contentShape(Rectangle())
                .background {
                    RoundedRectangle(cornerRadius: ChimpRadius.chimpCard)
                        .strokeBorder(Color(.chimpOutline), style: StrokeStyle(lineWidth: ChimpBorder.regular, dash: [8, 6]))
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Buy a card"))
        .accessibilityHint(Text("Opens the ChimpDAO shop"))
    }

    private func cards(_ cards: [WalletContent.Card], perAsset: Bool) -> some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: ChimpSpacing.m), GridItem(.flexible(), spacing: ChimpSpacing.m)],
            spacing: ChimpSpacing.m
        ) {
            ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                Button {
                    if model.content != nil { onOpenDrawer(.card(card.id)) }
                } label: {
                    // Montants par actif (« 12.5 XLM · 100 USDC ») : « on card » laisse la place au montant.
                    ChimpCard(name: card.name, color: card.color, number: card.number, amount: card.amount, subtitle: perAsset ? nil : "on card", cardKey: card.usesDesign ? card.id : nil)
                }
                .buttonStyle(ChimpBouncyPressStyle())
                .chimpCascadeAppear(index: index + 1)
            }
            buyCardSlot
                .chimpCascadeAppear(index: cards.count + 1)
        }
    }

    // MARK: Erreur

    private var failure: some View {
        VStack(spacing: ChimpSpacing.xl) {
            if let problem = model.securityProblem {
                ChimpySays(text: LocalizedStringKey(problem), pose: .stop)
            } else {
                ChimpySays(text: "I can't reach the jungle right now. Check your connection.", pose: .crawl)
            }
            ChimpButton("Try again") {
                Task { await model.refresh() }
            }
        }
        .padding(.top, ChimpSpacing.s)
    }
}

extension WalletAction {
    var title: LocalizedStringKey {
        switch self {
        case .send: "Send"
        case .receive: "Receive"
        case .move: "Move"
        case .swap: "Swap"
        }
    }

    var systemImage: String {
        switch self {
        case .send: "arrow.up.right"
        case .receive: "arrow.down.left"
        case .move: "arrow.up.arrow.down"
        case .swap: "arrow.left.arrow.right"
        }
    }
}

#Preview("Maquette") {
    NavigationStack {
        WalletView(model: WalletViewModel(dataSource: MockWalletDataSource()), onSettings: {})
    }
}

#Preview("Erreur · sombre") {
    NavigationStack {
        WalletView(model: WalletViewModel(dataSource: MockWalletDataSource(scenario: .networkError)))
    }
    .preferredColorScheme(.dark)
}
