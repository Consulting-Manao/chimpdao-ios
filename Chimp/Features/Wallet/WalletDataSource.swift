import Foundation

/// Montant d'un actif, en unités de l'actif (« 25 » USDC), jamais en unités on-chain.
struct AssetAmount: Hashable, Sendable, Codable {
    var code: String
    var amount: Decimal
}

/// Soldes du Wallet : montants par actif de chaque tiroir, et prix en dollars lus au même moment.
///
/// Donnée encore sans source décidée : `weeklyChange`, facultatif et masqué s'il manque.
/// Le prénom n'en fait pas partie : il vient du téléphone (`WalletDataSource.firstName`), même si la lecture échoue.
struct WalletSnapshot: Equatable, Codable {
    /// Devise d'affichage choisie dans les réglages (I3) au moment de la lecture ; son prix est dans `usdPrices`.
    var currency: DisplayCurrency
    /// Main : le compte partagé par toutes les cartes.
    var main: DrawerBalance
    /// Wallets des cartes (Pockets).
    var cards: [CardBalance]
    /// Variation sur 7 jours (source à confirmer : oracles de prix, historique).
    var weeklyChange: Decimal?
    /// Prix en dollars par code d'actif (USDC = 1), plus celui de la devise d'affichage. Un actif détenu **sans prix**, ou
    /// une devise sans prix : pas de total, l'écran affiche les montants par actif (comme le terminal, décision du
    /// 2026-09-29).
    var usdPrices: [String: Decimal]
    /// Heure de la lecture des soldes.
    var fetchedAt: Date
    /// Une position de Grow n'a pas pu être lue (service muet, position à renouveler) : elle n'est dans aucun montant, et
    /// aucun tiroir ne peut se dire vide.
    var isMissingPositions = false

    /// Conversion dans la devise d'affichage.
    var money: DisplayMoney { DisplayMoney(currency: currency, usdPrices: usdPrices) }

    /// Tous les avoirs, tiroirs confondus, positions de Grow comprises.
    var allAssets: [AssetAmount] { ([main] + cards.map(\.balance)).flatMap(\.all) }
}

/// Les positions de Grow du compte (`GrowModel.positions`), par adresse de tiroir, dans l'actif du pot.
struct GrowPositions: Equatable {
    var read: [String: [AssetAmount]]
    /// Faux : une position n'a pas pu être lue, elle n'est pas dans `read`.
    var isComplete: Bool
}

/// Solde d'un tiroir : ses actifs, plus ses positions de Grow.
struct DrawerBalance: Equatable, Codable {
    var assets: [AssetAmount]
    /// Ce que le tiroir a mis à pousser chez un protocole (vault DeFindex, prêt XOXNO, Sentora), dans l'actif du pot.
    /// Les jetons d'un émetteur (CETES, USDY) et les xSolvBTC n'y sont pas : ce sont des soldes, déjà dans `assets`.
    var positions: [AssetAmount] = []

    var all: [AssetAmount] { assets + positions }
    /// Prêt à dépenser : tout ce qui n'est pas de l'épargne.
    var ready: [AssetAmount] { assets.filter { !Self.isSavings($0.code) } }
    /// Ce qui pousse (B1 « Growing ») : les jetons d'épargne détenus (CETES, USDY), puis les positions.
    var growing: [AssetAmount] { (assets.filter { Self.isSavings($0.code) } + positions).filter { $0.amount != 0 } }

    /// Un actif qui ne s'envoie pas (CETES) : de l'épargne, rangée dans « Growing ».
    static func isSavings(_ code: String) -> Bool {
        SendAsset.allCases.first { $0.code == code }.map { !$0.isSendable } ?? false
    }
}

/// Wallet d'une carte.
struct CardBalance: Equatable, Identifiable, Codable {
    /// Clé publique de la carte (hexadécimal) : identité stable.
    var id: String
    /// Numéro de la carte (`token_id` de son NFT) sur 4 chiffres, « ···· » s'il est inconnu.
    var number: String
    /// Nom et couleur choisis par l'utilisateur (données locales).
    var name: String
    var color: ChimpCardColor
    /// La carte s'affiche avec le dessin de son NFT (choix local, « Rename & colour »).
    var usesDesign = false
    var assets: [AssetAmount]
    /// Adresse C du wallet de la carte (sa Pocket), `nil` si elle n'en a pas.
    var pocket: String? = nil
    /// Numéro du NFT, s'il a pu être lu.
    var tokenID: UInt32? = nil
    /// Puce de la carte, d'après la courbe déclarée par le compte ; `nil` dans les données factices.
    var chip: ChipKind? = nil
    /// Positions de Grow de son wallet (`DrawerBalance.positions`).
    var positions: [AssetAmount] = []

    var balance: DrawerBalance { DrawerBalance(assets: assets, positions: positions) }
}

/// Source des soldes du Wallet : `ChainWalletDataSource` dans l'app, `MockWalletDataSource` dans le catalogue.
protocol WalletDataSource {
    /// Prénom saisi à l'onboarding (A4), lu sur le téléphone : l'en-tête l'affiche même si les soldes n'arrivent pas.
    var firstName: String? { get }
    func fetchWallet() async throws -> WalletSnapshot
    /// « Tirer pour rafraîchir » : oublier les lectures gardées en mémoire, pour tout relire sur la chaîne.
    func discardCachedReads()
    /// Les derniers soldes lus du compte affiché, gardés sur le téléphone (`BalanceStore`), à montrer en attendant la chaîne.
    func storedWallet() -> WalletSnapshot?
    /// Le Main affiché (J3 : une fête par compte) ; `nil` sans compte.
    var accountAddress: String? { get }
}

extension WalletDataSource {
    func discardCachedReads() {}
    func storedWallet() -> WalletSnapshot? { nil }
    var accountAddress: String? { nil }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Données factices (noms et montants de la maquette), avec des scénarios pour tester chaque état.
final class MockWalletDataSource: WalletDataSource {
    enum Scenario: String, CaseIterable, Identifiable {
        /// Maquette B1 : Main $1,320 dont $500 dans le vault, deux cartes, variation hebdomadaire.
        case standard
        /// Même total, sans épargne.
        case withoutSavings
        /// Sans prénom ni variation hebdomadaire.
        case minimal
        /// Tout à zéro.
        case zeroBalance
        /// Aucune carte (ne devrait pas arriver : un compte a toujours une carte).
        case noCards
        /// Chargement qui ne se termine pas (pour voir le squelette).
        case loadingForever
        /// Erreur réseau dès le premier chargement.
        case networkError
        /// Premier chargement réussi, puis chaque rafraîchissement échoue.
        case staleAfterRefresh
        /// Prix du XLM illisible : montants par actif, pas de total en dollars.
        case pricesUnavailable

        var id: String { rawValue }
    }

    let scenario: Scenario
    /// Délai simulé du réseau.
    var delay: Duration
    private var callCount = 0

    var firstName: String? { scenario == .minimal ? nil : "Léo" }

    init(scenario: Scenario = .standard, delay: Duration = .milliseconds(800)) {
        self.scenario = scenario
        self.delay = delay
    }

    func fetchWallet() async throws -> WalletSnapshot {
        callCount += 1
        if scenario == .loadingForever {
            try await Task.sleep(for: .seconds(3600))
        }
        try await Task.sleep(for: delay)
        switch scenario {
        case .networkError:
            throw URLError(.notConnectedToInternet)
        case .staleAfterRefresh where callCount > 1:
            throw URLError(.timedOut)
        default:
            return snapshot
        }
    }

    private var snapshot: WalletSnapshot {
        // Montants de la maquette B1 : Main $820 disponibles (dont $600 en XLM à $0.20) + $500 dans le vault, Jungle $62.50,
        // Banana $102.50 (dont $2.50 en XLM).
        let jungle = CardBalance(
            id: "jungle", number: "0421", name: "Jungle", color: .jungle, assets: [usdc("62.50")], pocket: MockReceiveDataSource.jungleAddress
        )
        let banana = CardBalance(
            id: "banana", number: "0688", name: "Banana", color: .banana, assets: [xlm("12.50"), usdc("100")],
            pocket: MockReceiveDataSource.bananaAddress
        )
        var snapshot = WalletSnapshot(
            currency: .usd,
            main: DrawerBalance(assets: [xlm("3000"), usdc("220")], positions: [xlm("2500")]),
            cards: [jungle, banana],
            weeklyChange: Decimal(string: "6.20")!,
            usdPrices: ["XLM": Decimal(string: "0.2")!, "USDC": 1],
            fetchedAt: .now
        )
        switch scenario {
        case .withoutSavings:
            snapshot.main.positions = []
            snapshot.main.assets = [xlm("3000"), usdc("720")]
        case .minimal:
            snapshot.weeklyChange = nil
        case .zeroBalance:
            snapshot.main = DrawerBalance(assets: [xlm("0"), usdc("0")])
            snapshot.cards = snapshot.cards.map { card in
                var card = card
                card.assets = [xlm("0"), usdc("0")]
                return card
            }
            snapshot.weeklyChange = nil
        case .noCards:
            snapshot.cards = []
        case .pricesUnavailable:
            snapshot.usdPrices = ["USDC": 1]
            snapshot.weeklyChange = nil
        default:
            break
        }
        return snapshot
    }

    private func xlm(_ value: String) -> AssetAmount { AssetAmount(code: "XLM", amount: Decimal(string: value)!) }
    private func usdc(_ value: String) -> AssetAmount { AssetAmount(code: "USDC", amount: Decimal(string: value)!) }
}
#endif
