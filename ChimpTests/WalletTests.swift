import Foundation
import stellarsdk
import SwiftUI
import Testing
@testable import ChimpDAO

/// Étape 5A : le vrai Wallet. Prix (`prices.ts`), cartes du compte (`cards()`), lecture des soldes, affichage, Recevoir.
/// Vecteurs XDR calculés avec `@stellar/stellar-sdk` 17.0.1 (comme aux étapes précédentes).
struct WalletTests {
    private static let cardKey = try! ChipPublicKey(hex:
        "049c8b29c76710018ed080005d7219800fb5fdc6d60c241a720a019545780def86c60bd495b97fc35aa3b144cf5f3bdda514cf9579eac3b426ee02e17797255beb"
    )
    private static let otherKey = Fixture.infineonKey
    private static let account = Fixture.account
    private static let pocket = "CCGYGX2HBP464WZWXHHFOMS25CMIBKH3PUKOKRESOM3Z2W4UJRLLJ72Q"

    private func decode(_ base64: String) throws -> SCValXDR {
        try SCValXDR(from: XDRDecoder(data: Data(base64Encoded: base64)!))
    }

    private func base64(_ value: SCValXDR) throws -> String {
        Data(try XDREncoder.encode(value)).base64EncodedString()
    }

    // MARK: Prix (prices.test.ts ; les totaux sont dans `DisplayCurrencyTests`)

    @Test("Oracle : argument `Asset::Other(XLM)` identique au SDK JS ; `PriceData` décodé à 14 décimales, `None` ou prix nul → pas de prix ; stablecoins à 1 $ sans aucune lecture réseau")
    @MainActor func oracle() async throws {
        #expect(try base64(ReflectorPriceOracle.assetArgument("XLM")) == "AAAAEAAAAAEAAAACAAAADwAAAAVPdGhlcgAAAAAAAA8AAAADWExNAA==")

        let priceData = try decode("AAAAEQAAAAEAAAACAAAADwAAAAVwcmljZQAAAAAAAAoAAAAAAAAAAAAAFQKzFPl1AAAADwAAAAl0aW1lc3RhbXAAAAAAAAAFAAAAAGqxO4A=")
        #expect(ReflectorPriceOracle.price(from: priceData, decimals: 14) == Decimal(string: "0.23101338614133")!)
        #expect(ReflectorPriceOracle.price(from: .void, decimals: 14) == nil)
        let zero = SCValXDR.map([SCMapEntryXDR(key: .symbol("price"), val: .i128(Int128PartsXDR(hi: 0, lo: 0)))])
        #expect(ReflectorPriceOracle.price(from: zero, decimals: 14) == nil)

        // Adresse RPC invalide : un appel réseau échouerait, la réponse prouve qu'il n'y en a pas eu.
        let config = PriceOracleConfig(
            rpc: URL(string: "https://invalid.invalid")!, passphrase: "", cexFeed: "", fxFeed: "",
            simulationSource: PriceOracleConfig.reflector.simulationSource, decimals: 14,
            cacheDuration: .seconds(300), stableUSD: ["USDC"]
        )
        #expect(await ReflectorPriceOracle(config: config).usdPrices(for: ["usdc"]) == ["USDC": 1])
    }

    // MARK: cards() (readAccountCards)

    @Test("`cards()` : Vec<CardSigner> du SDK JS décodé (clé et courbe, P-256 aussi) ; courbe inconnue ou clé mal formée → erreur, jamais une liste raccourcie")
    func decodeCards() throws {
        let raw = try decode("AAAAEAAAAAEAAAABAAAAEQAAAAEAAAACAAAADwAAAAVjdXJ2ZQAAAAAAABAAAAABAAAAAQAAAA8AAAAJU2VjcDI1NmsxAAAAAAAADwAAAANrZXkAAAAADQAAAEEEnIspx2cQAY7QgABdchmAD7X9xtYMJBpyCgGVRXgN74bGC9SVuX/DWqOxRM9fO92lFM+VeerDtCbuAuF3lyVb6wAAAA==")
        let cards = try ChimpAccountClient.decodeCards(raw)
        #expect(cards.count == 1)
        #expect(cards.first?.publicKey == Self.cardKey)
        #expect(cards.first?.curve == .secp256k1)
        // Aller-retour avec l'encodage du constructeur (déjà vérifié contre le terminal), pour P-256 aussi.
        let r1 = ChipAuthEncoding.cardSigner(publicKey: Fixture.duoxKey, curve: .p256)
        #expect(try ChimpAccountClient.decodeCards(.vec([r1])).first?.curve == .p256)

        let unknown = SCValXDR.map([
            SCMapEntryXDR(key: .symbol("curve"), val: .vec([.symbol("Ed25519")])),
            SCMapEntryXDR(key: .symbol("key"), val: .bytes(Self.cardKey.bytes)),
        ])
        #expect(throws: StellarError.self) { try ChimpAccountClient.decodeCards(.vec([unknown])) }
        let short = SCValXDR.map([
            SCMapEntryXDR(key: .symbol("curve"), val: .vec([.symbol("Secp256k1")])),
            SCMapEntryXDR(key: .symbol("key"), val: .bytes(Data(repeating: 4, count: 33))),
        ])
        #expect(throws: StellarError.self) { try ChimpAccountClient.decodeCards(.vec([short])) }
        #expect(throws: StellarError.self) { try ChimpAccountClient.decodeCards(.void) }
    }

    // MARK: Lecture du Wallet (loadAccountView)

    @MainActor
    private func session(cards: [SavedCard], firstName: String? = "Léo") -> AppSession {
        var wallet = LocalWallet()
        wallet.firstName = firstName
        wallet.account = SavedAccount(address: Self.account, cards: cards)
        return AppSession(store: InMemoryLocalWalletStore(wallet), config: .testnet)
    }

    private static let savedCard = SavedCard(publicKey: cardKey.hex, chip: "infineon2Go", tokenID: 7, pocket: pocket, name: "Banana", color: "banana")

    @Test("Wallet : cartes du compte dans l'ordre du contrat, nom, couleur et numéro locaux, soldes de chaque tiroir")
    @MainActor func readsWallet() async throws {
        let chain = FakeWalletChain()
        chain.members = [Self.cardKey, Self.otherKey]
        chain.balances = [
            Self.account: [AssetAmount(code: "XLM", amount: 100), AssetAmount(code: "USDC", amount: 0)],
            Self.pocket: [AssetAmount(code: "XLM", amount: 0), AssetAmount(code: "USDC", amount: 25)],
            "CALWOI2Z6NZ5ULEYRXZZTN7M35CMWMS6YJXTQTVPIOQXKEKWKTVELEMX": [AssetAmount(code: "XLM", amount: 0), AssetAmount(code: "USDC", amount: 0)],
        ]
        chain.pockets = [Self.otherKey: "CALWOI2Z6NZ5ULEYRXZZTN7M35CMWMS6YJXTQTVPIOQXKEKWKTVELEMX"]
        chain.tokens = [Self.otherKey: 12]
        let oracle = FakeOracle(prices: ["XLM": Decimal(string: "0.25")!, "USDC": 1])
        let source = ChainWalletDataSource(session: session(cards: [Self.savedCard]), chain: chain, oracle: oracle)

        let snapshot = try await source.fetchWallet()
        #expect(source.firstName == "Léo")
        #expect(snapshot.main.assets == [AssetAmount(code: "XLM", amount: 100), AssetAmount(code: "USDC", amount: 0)])
        #expect(snapshot.cards.map(\.id) == [Self.cardKey.hex, Self.otherKey.hex])
        #expect(snapshot.cards[0].name == "Banana")
        #expect(snapshot.cards[0].color == .banana)
        #expect(snapshot.cards[0].number == "0007")
        #expect(snapshot.cards[0].assets.last == AssetAmount(code: "USDC", amount: 25))
        // Carte inconnue sur ce téléphone : Pocket demandée à la factory, numéro lu sur le NFT, nom par défaut.
        #expect(snapshot.cards[1].number == "0012")
        #expect(snapshot.cards[1].color == .jungle)
        #expect(chain.pocketLookups == [Self.otherKey])
        // Prix demandés seulement pour les actifs détenus.
        #expect(oracle.requested == [["XLM", "USDC"]])
        #expect(snapshot.usdPrices["XLM"] == Decimal(string: "0.25")!)

        // Numéro illisible → « ···· » ; carte sans Pocket → aucun solde ; tout à zéro → aucun prix à demander.
        let bare = FakeWalletChain()
        bare.members = [Self.otherKey]
        bare.balances = [Self.account: [AssetAmount(code: "XLM", amount: 0), AssetAmount(code: "USDC", amount: 0)]]
        let bareOracle = FakeOracle(prices: [:])
        let bareSnapshot = try await ChainWalletDataSource(session: session(cards: []), chain: bare, oracle: bareOracle).fetchWallet()
        #expect(bareSnapshot.cards.first?.number == "····")
        #expect(bareSnapshot.cards.first?.assets == [])
        #expect(bareOracle.requested.isEmpty)

        // Les cartes du compte deviennent des indices « carte → compte », sans réécrire s'ils existent.
        let hinted = FakeWalletChain()
        hinted.members = [Self.cardKey]
        hinted.balances = [
            Self.account: [AssetAmount(code: "XLM", amount: 0)],
            Self.pocket: [AssetAmount(code: "XLM", amount: 0)],
        ]
        var stored = LocalWallet()
        stored.account = SavedAccount(address: Self.account, cards: [Self.savedCard])
        let store = InMemoryLocalWalletStore(stored)
        let hintedSession = AppSession(store: store, config: .testnet)
        let hintedSource = ChainWalletDataSource(session: hintedSession, chain: hinted, oracle: FakeOracle(prices: [:]))
        _ = try await hintedSource.fetchWallet()
        #expect(hintedSession.wallet.hint(for: Self.cardKey) == Self.account)
        let saves = store.saveCount
        _ = try await hintedSource.fetchWallet()
        #expect(store.saveCount == saves)

        // La devise choisie est lue avec les actifs détenus : le prix de la livre est demandé à l'oracle.
        let gbpOracle = FakeOracle(prices: ["USDC": 1, "GBP": Decimal(string: "1.25")!])
        let gbpChain = FakeWalletChain()
        gbpChain.balances = [Self.account: [AssetAmount(code: "USDC", amount: 10)]]
        let gbpSession = AppSession(
            store: InMemoryLocalWalletStore(LocalWallet(account: SavedAccount(address: Self.account, cards: []))),
            config: .testnet, preferences: AppPreferences(store: InMemoryPreferencesStore([.currency: "gbp"]))
        )
        let gbp = try await ChainWalletDataSource(session: gbpSession, chain: gbpChain, oracle: gbpOracle).fetchWallet()
        #expect(gbp.currency == .gbp)
        #expect(gbpOracle.requested == [["USDC", "GBP"]])

        // Pas de compte sur le téléphone : erreur.
        let empty = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
        let noAccount = ChainWalletDataSource(session: empty, chain: FakeWalletChain(), oracle: FakeOracle(prices: [:]))
        await #expect(throws: ChainWalletDataSource.ReadError.self) { try await noAccount.fetchWallet() }
    }

    // MARK: Revue de sécurité F2 (2026-10-16)

    private static let attackerPocket = Fixture.xlmSAC

    @Test("F2 : la Pocket de la carte n°7 est bien l'adresse prédite (factory + sha256(clé)) sur testnet")
    func realPocketMatchesPrediction() throws {
        #expect(try PocketFactoryClient.predictedPocket(factory: ChimpNetworkConfig.testnet.contracts.factory, publicKey: Self.cardKey, network: .testnet) == Self.pocket)
    }

    @Test("F2 : un RPC qui annonce une autre Pocket pour une carte est refusé ; rien n'est lu à cette adresse")
    @MainActor func rpcPocketMustMatchPrediction() async {
        let chain = FakeWalletChain()
        chain.members = [Self.otherKey]
        chain.pockets = [Self.otherKey: Self.attackerPocket]
        chain.balances = [
            Self.account: [AssetAmount(code: "XLM", amount: 1)],
            Self.attackerPocket: [AssetAmount(code: "USDC", amount: 1_000_000)],
        ]
        let source = ChainWalletDataSource(session: session(cards: []), chain: chain, oracle: FakeOracle(prices: [:]))
        await #expect(throws: PocketAddressError.self) { try await source.fetchWallet() }
        #expect(!chain.balanceReads.contains(Self.attackerPocket), "Rien n'est lu à l'adresse refusée")
        let model = WalletViewModel(dataSource: source)
        await model.refresh()
        #expect(model.phase == .failed)
        #expect(model.securityProblem?.contains("doesn't match the card") == true)
    }

    @Test("F2 : une Pocket enregistrée sur le téléphone qui n'est pas l'adresse prédite est refusée, au Wallet et à Recevoir")
    @MainActor func savedPocketMustMatchPrediction() async {
        let tampered = SavedCard(publicKey: Self.cardKey.hex, chip: "infineon2Go", tokenID: 7, pocket: Self.attackerPocket, name: "Banana", color: "banana")
        let chain = FakeWalletChain()
        chain.members = [Self.cardKey]
        chain.balances = [
            Self.account: [AssetAmount(code: "XLM", amount: 1)],
            Self.attackerPocket: [AssetAmount(code: "USDC", amount: 1_000_000)],
        ]
        let source = ChainWalletDataSource(session: session(cards: [tampered]), chain: chain, oracle: FakeOracle(prices: [:]))
        await #expect(throws: (any Error).self) { try await source.fetchWallet() }
        #expect(!chain.balanceReads.contains(Self.attackerPocket), "Rien n'est lu à l'adresse refusée, même en avance")
        await #expect(throws: (any Error).self) { try await LocalReceiveDataSource(session: session(cards: [tampered]), chain: chain).fetchReceiveOptions() }
    }

    @Test("Wallet : un solde illisible fait échouer la lecture (jamais « zéro »), pour garder les soldes précédents ; le prénom reste affiché")
    @MainActor func balanceFailureThrows() async {
        let chain = FakeWalletChain()
        chain.members = [Self.cardKey]
        chain.balances = [Self.account: [AssetAmount(code: "XLM", amount: 1)]]
        // Pas de solde pour la Pocket : le faux lève une erreur.
        let source = ChainWalletDataSource(session: session(cards: [Self.savedCard], firstName: "Barth"), chain: chain, oracle: FakeOracle(prices: [:]))
        await #expect(throws: (any Error).self) { try await source.fetchWallet() }

        let model = WalletViewModel(dataSource: source)
        #expect(model.firstName == "Barth")
        await model.refresh()
        #expect(model.phase == .failed)
        #expect(model.firstName == "Barth")
    }

    // MARK: Affichage

    private func snapshot(prices: [String: Decimal]) -> WalletSnapshot {
        WalletSnapshot(
            currency: .usd,
            main: DrawerBalance(assets: [AssetAmount(code: "XLM", amount: 1000), AssetAmount(code: "USDC", amount: 20)]),
            cards: [CardBalance(id: "k", number: "0007", name: "Banana", color: .banana, assets: [AssetAmount(code: "USDC", amount: 25)])],
            weeklyChange: 1, usdPrices: prices, fetchedAt: .distantPast
        )
    }

    @Test("Affichage : tout en dollars quand chaque actif détenu a un prix ; sans prix du XLM, montants par actif là où il y a du XLM ; tout à zéro, solde nul")
    @MainActor func formats() {
        let dollars = WalletViewModel.format(snapshot(prices: ["XLM": Decimal(string: "0.2")!, "USDC": 1]))
        let currency = Decimal.FormatStyle.Currency(code: "USD").presentation(.narrow)
        #expect(dollars.total == Decimal(245).formatted(currency))
        #expect(dollars.mainAmount == Decimal(220).formatted(currency))
        #expect(dollars.cards.first?.amount == Decimal(25).formatted(currency))
        #expect(dollars.cards.first?.number == "0007")
        #expect(!dollars.isShowingAssetAmounts)
        #expect(dollars.weeklyChange != nil)

        let mixed = WalletViewModel.format(snapshot(prices: ["USDC": 1]))
        let number = { (value: Decimal) in value.formatted(.number.precision(.fractionLength(0...2))) }
        #expect(mixed.isShowingAssetAmounts)
        #expect(mixed.total == "\(number(1000)) XLM · \(number(45)) USDC")
        #expect(mixed.mainAmount == "\(number(1000)) XLM · \(number(20)) USDC")
        #expect(mixed.cards.first?.amount == Decimal(25).formatted(currency))
        #expect(mixed.weeklyChange == nil)

        var empty = snapshot(prices: [:])
        empty.main.assets = [AssetAmount(code: "XLM", amount: 0)]
        empty.cards[0].assets = []
        let zero = WalletViewModel.format(empty)
        #expect(zero.isZeroBalance)
        #expect(!zero.isShowingAssetAmounts)
    }

    // MARK: Ce qui pousse (2026-12-15)

    @Test("Argent qui pousse : Main (vault XLM, prêt USDC, CETES) et une carte (prêt seul) ; le total, chaque tiroir, leur page et leur retrait comptent tout, une fois")
    @MainActor func grownMoneyIsCounted() async throws {
        // Main : 100 USDC et 10 CETES (0,50 $) en solde, 1 000 XLM dans le vault (250 $, aucun XLM en solde), 50 USDC prêtés.
        // La carte : rien en solde, 40 USDC prêtés. Total : 100 + 0,50 + 250 + 50 + 40 = 440,50 $.
        let chain = FakeWalletChain()
        chain.members = [Self.cardKey]
        chain.balances = [
            Self.account: [AssetAmount(code: "XLM", amount: 0), AssetAmount(code: "USDC", amount: 100), AssetAmount(code: "CETES", amount: 10)],
            Self.pocket: [AssetAmount(code: "XLM", amount: 0), AssetAmount(code: "USDC", amount: 0), AssetAmount(code: "CETES", amount: 0)],
        ]
        let oracle = FakeOracle(prices: ["XLM": Decimal(string: "0.25")!, "USDC": 1, "CETES": Decimal(string: "0.05")!])
        let session = session(cards: [Self.savedCard])
        let source = ChainWalletDataSource(session: session, chain: chain, oracle: oracle, positions: {
            GrowPositions(read: [
                Self.account: [AssetAmount(code: "XLM", amount: 1000), AssetAmount(code: "USDC", amount: 50)],
                Self.pocket: [AssetAmount(code: "USDC", amount: 40)],
            ], isComplete: true)
        })
        let wallet = WalletViewModel(dataSource: source)
        await wallet.refresh()
        let content = try #require(wallet.content)
        let money = try #require(wallet.snapshot?.money)

        // Le XLM n'est que dans le vault : son prix est demandé quand même, sinon tout retomberait sur les quantités.
        #expect(oracle.requested.first?.contains("XLM") == true)
        #expect(content.total == money.text(Decimal(string: "440.5")!))
        #expect(!content.isShowingAssetAmounts && !content.isMissingPositions && !content.isZeroBalance)
        #expect(content.mainAmount == money.text(Decimal(string: "400.5")!))
        // Le partage de Main est celui de sa page : les CETES poussent, ils ne sont pas « prêts ».
        #expect(content.mainReady == money.text(100, style: .upToDigits))
        #expect(content.mainGrowing == money.text(Decimal(string: "300.5")!, style: .upToDigits))
        #expect(content.cards.first?.amount == money.text(40))

        let main = DrawerDetailModel(selection: .main, wallet: wallet, session: session)
        let mainSplit = try #require(main.split)
        #expect(mainSplit.total == content.mainAmount)
        #expect(mainSplit.readyTotal == money.text(100))
        #expect(mainSplit.growingTotal == money.text(Decimal(string: "300.5")!))

        let card = DrawerDetailModel(selection: .card(Self.cardKey.hex), wallet: wallet, session: session)
        let cardSplit = try #require(card.split)
        #expect(cardSplit.total == content.cards.first?.amount)
        #expect(cardSplit.growingTotal == money.text(40))
        #expect(cardSplit.readyWeight == 0)
        // Son seul argent est prêté : ni « wallet vide », ni « Nothing on it » au retrait.
        #expect(card.content?.isEmpty == false)
        let removal = try #require(card.removalTarget)
        #expect(!removal.walletIsEmpty)
        #expect(removal.walletAmount == money.text(40))
        #expect(removal.mainAmount == content.mainAmount)
        #expect(EasterEggRules.usdTotal(try #require(wallet.snapshot)) == Decimal(string: "440.5"))
        #expect(session.balances.snapshot(of: Self.account)?.main.positions.count == 2, "Gardés avec leurs positions")
    }

    @Test("Grow : le vault et le prêt comptent, pas les CETES (déjà un solde) ; une position illisible n'efface pas les autres, n'est jamais comptée en silence, et rien ne se dit vide")
    @MainActor func growPositions() async throws {
        let grow = GrowModel(
            service: MockVaultService(delay: .zero), savingsService: MockSavingsService(delay: .zero),
            lendingServices: [.xoxno: MockLendingService(delay: .zero)]
        )
        await grow.refresh()
        let vault = AssetAmount(code: "XLM", amount: Decimal(string: "50.12")!)
        #expect(grow.pots.contains { $0.mark == .etherfuse }, "Les CETES de Main sont un pot de Grow…")
        #expect(grow.positions == GrowPositions(read: [MockReceiveDataSource.mainAddress: [
            vault, AssetAmount(code: "USDC", amount: MockLendingService.positionValue),
        ]], isComplete: true), "… mais pas une position : le Wallet les lit avec les soldes")
        #expect(grow.positionPots(drawerAddress: MockReceiveDataSource.mainAddress).map(\.mark) == [.defindex, .xoxno])

        /// Le Wallet de Main (100 USDC, ou rien) avec ce que Grow a lu.
        func wallet(usdc: Decimal, _ grow: GrowModel) async -> (WalletViewModel, AppSession) {
            let chain = FakeWalletChain()
            chain.balances = [Self.account: [AssetAmount(code: "XLM", amount: 0), AssetAmount(code: "USDC", amount: usdc)]]
            // Les tiroirs factices de Grow ont leur propre adresse de Main : ses positions sont celles de ce compte.
            let read = grow.positions.read[MockReceiveDataSource.mainAddress].map { [Self.account: $0] } ?? [:]
            let positions = GrowPositions(read: read, isComplete: grow.positions.isComplete)
            let opened = self.session(cards: [])
            let model = WalletViewModel(dataSource: ChainWalletDataSource(
                session: opened, chain: chain, oracle: FakeOracle(prices: ["XLM": Decimal(string: "0.25")!, "USDC": 1]), positions: { positions }
            ))
            await model.refresh()
            return (model, opened)
        }

        // Prêt XOXNO à renouveler : sa valeur est inconnue, le vault compte quand même (100 + 50,12 × 0,25 = 112,53 $).
        let renewal = GrowModel(service: MockVaultService(delay: .zero), lendingServices: [.xoxno: MockLendingService(scenario: .needsRenewal, delay: .zero)])
        await renewal.refresh()
        #expect(renewal.positions == GrowPositions(read: [MockReceiveDataSource.mainAddress: [vault]], isComplete: false))
        let (partial, session) = await wallet(usdc: 100, renewal)
        let money = try #require(partial.snapshot?.money)
        #expect(partial.content?.mainAmount == money.text(Decimal(string: "112.53")!))
        #expect(partial.content?.isMissingPositions == true, "L'écran dit ce qui manque")
        #expect(partial.snapshot.flatMap(EasterEggRules.usdTotal) == nil, "Pas de fête des 1 000 $ sur un total incomplet")
        #expect(session.balances.snapshot(of: Self.account) == nil, "Un total incomplet n'est pas gardé pour le prochain lancement")

        // Vault muet, rien d'autre en solde : Main n'est pas « vide », on ne sait pas.
        let silent = GrowModel(service: MockVaultService(scenario: .vaultUnavailable, delay: .zero))
        await silent.refresh()
        let (unknown, unknownSession) = await wallet(usdc: 0, silent)
        #expect(unknown.content?.isZeroBalance == false)
        #expect(DrawerDetailModel(selection: .main, wallet: unknown, session: unknownSession).content?.isEmpty == false)
    }

    // MARK: Soldes gardés et l'œil (2026-11-04)

    @Test("Lancement : sans soldes gardés un squelette ; avec, les derniers soldes s'affichent tout de suite puis ceux de la chaîne les remplacent ; le fichier est relu tel quel, effacé avec le reste")
    @MainActor func storedBalancesShowFirst() async throws {
        let fresh = WalletViewModel(dataSource: MockWalletDataSource())
        #expect(fresh.phase == .loading)
        #expect(fresh.content == nil)

        let session = session(cards: [Self.savedCard])
        var old = snapshot(prices: ["XLM": Decimal(string: "0.2")!, "USDC": 1])
        old.cards = []
        session.balances.save(old, of: Self.account)
        let chain = FakeWalletChain()
        chain.members = [Self.cardKey]
        chain.balances = [
            Self.account: [AssetAmount(code: "XLM", amount: 100), AssetAmount(code: "USDC", amount: 0)],
            Self.pocket: [AssetAmount(code: "USDC", amount: 25)],
        ]
        // Le Wallet lit aussi Grow (rien n'y pousse ici) : sans positions, une lecture n'est pas gardée.
        let gate = ReadGate()
        let source = GatedSource(ChainWalletDataSource(
            session: session, chain: chain, oracle: FakeOracle(prices: ["XLM": 1, "USDC": 1]), positions: { GrowPositions(read: [:], isComplete: true) }
        ), gate: gate)
        let model = WalletViewModel(dataSource: source)
        let loading = Task { await model.loadIfNeeded() }
        await eventually { model.content != nil }
        #expect(model.phase == .loaded, "Pas de squelette : les soldes du téléphone d'abord")
        #expect(model.content == WalletViewModel.format(old))
        #expect(model.isUpdatingStoredData)
        gate.open()
        await loading.value
        #expect(!model.isUpdatingStoredData)
        #expect(model.snapshot?.cards.count == 1, "Remplacés par la lecture de la chaîne")
        #expect(session.balances.snapshot(of: Self.account)?.cards.count == 1, "La nouvelle lecture est gardée")

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = try FileBalanceStore(network: .testnet, directory: folder)
        let saved = snapshot(prices: ["USDC": 1])
        file.save(saved, of: Self.account)
        #expect(try FileBalanceStore(network: .testnet, directory: folder).snapshot(of: Self.account) == saved)
        try file.erase()
        #expect(file.snapshot(of: Self.account) == nil)

        let erased = AppSession(store: InMemoryLocalWalletStore(), config: .testnet, balances: InMemoryBalanceStore())
        erased.balances.save(saved, of: Self.account)
        try erased.eraseEverything()
        #expect(erased.balances.snapshot(of: Self.account) == nil)
    }

    @Test("L'œil : chaque montant devient « **** », variation comprise, rien d'autre ne change ; dans un reçu, seules les lignes de montant sont cachées")
    @MainActor func maskedAmounts() {
        let content = WalletViewModel.format(snapshot(prices: ["XLM": Decimal(string: "0.2")!, "USDC": 1]))
        let masked = WalletViewModel.masked(content)
        #expect(masked.total == "****")
        #expect(masked.mainAmount == "****")
        #expect(masked.weeklyChange == "****")
        #expect(masked.cards.map(\.amount) == ["****"])
        #expect(masked.cards.map(\.name) == content.cards.map(\.name))
        #expect(masked.isZeroBalance == content.isZeroBalance)

        #expect(ChimpPrivacy.amount("$25.00", hidden: true) == "****")
        #expect(ChimpPrivacy.amount("$25.00", hidden: false) == "$25.00")
        #expect(WalletViewModel.hiddenAmount == ChimpPrivacy.hiddenAmount)
        let line = { (id: String) in ActivityReceipt.Line(id: id, label: "x", value: .text("y")) }
        for id in ["gave", "got", "minimum", "putIn", "shares", "gaveBack", "amount", "bridgeFee"] {
            #expect(line(id).isAmount, "\(id) est un montant")
        }
        for id in ["fee", "status", "to", "from", "route", "protocol", "via", "card"] {
            #expect(!line(id).isAmount, "\(id) n'est pas un montant (« Confirmed », une adresse…)")
        }
    }

    @Test("L'œil : gardé dans les préférences, effacé par « Erase everything »")
    @MainActor func hiddenPreference() {
        let store = InMemoryPreferencesStore()
        let preferences = AppPreferences(store: store)
        let model = WalletViewModel(dataSource: MockWalletDataSource(), preferences: preferences)
        #expect(!model.hidesBalances)
        model.toggleBalancesHidden()
        #expect(AppPreferences(store: store).hidesBalances, "Retrouvé au prochain lancement")
        preferences.reset()
        #expect(!AppPreferences(store: store).hidesBalances)
    }

    // MARK: Recevoir

    @Test("Recevoir : le Main account puis le wallet de chaque carte du compte, même liée depuis un autre téléphone")
    @MainActor func receiveAddresses() async throws {
        let otherPocket = "CALWOI2Z6NZ5ULEYRXZZTN7M35CMWMS6YJXTQTVPIOQXKEKWKTVELEMX"
        let chain = FakeWalletChain()
        chain.members = [Self.otherKey, Self.cardKey]
        chain.pockets = [Self.otherKey: otherPocket]
        // Seule la carte Banana est connue du téléphone ; l'autre a été liée ailleurs.
        let options = try await LocalReceiveDataSource(session: session(cards: [Self.savedCard]), chain: chain).fetchReceiveOptions()
        #expect(options.network == .testnet)
        #expect(options.drawers.map(\.address) == [Self.account, otherPocket, Self.pocket], "Dans l'ordre du contrat, comme le Wallet")
        #expect(options.drawers.last?.kind == .card(name: "Banana", color: .banana))
        #expect(chain.pocketLookups == [Self.otherKey], "Une Pocket gardée au téléphone n'est pas redemandée")
        // La Pocket de la carte liée ailleurs ne se lit pas : la lecture échoue, la carte n'est jamais tue.
        chain.unreadablePockets = [Self.otherKey]
        await #expect(throws: URLError.self) { try await LocalReceiveDataSource(session: session(cards: [Self.savedCard]), chain: chain).fetchReceiveOptions() }
        chain.unreadablePockets = []

        let model = ReceiveViewModel(dataSource: LocalReceiveDataSource(session: session(cards: [Self.savedCard]), chain: chain))
        await model.load()
        #expect(model.sections.map(\.group) == [.main, .cards])
        #expect(model.sections.last?.drawers.count == 2)
    }
}

// MARK: Faux

/// Une porte que le test ouvre : la lecture d'une source se met en attente derrière, sans délai chronométré.
@MainActor
private final class ReadGate {
    private var isOpen = false
    private var waiting: CheckedContinuation<Void, Never>?

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func open() {
        isOpen = true
        waiting?.resume()
        waiting = nil
    }
}

/// Une source dont la lecture attend la porte, pour voir ce que l'écran montre en attendant.
@MainActor
private struct GatedSource: WalletDataSource {
    let wrapped: WalletDataSource
    let gate: ReadGate
    init(_ wrapped: WalletDataSource, gate: ReadGate) {
        self.wrapped = wrapped
        self.gate = gate
    }
    var firstName: String? { wrapped.firstName }
    func storedWallet() -> WalletSnapshot? { wrapped.storedWallet() }
    func fetchWallet() async throws -> WalletSnapshot {
        await gate.wait()
        return try await wrapped.fetchWallet()
    }
}

private final class FakeWalletChain: WalletChain {
    var members: [ChipPublicKey] = []
    var balances: [String: [AssetAmount]] = [:]
    var pockets: [ChipPublicKey: String] = [:]
    var tokens: [ChipPublicKey: UInt32] = [:]
    var unreadablePockets: Set<ChipPublicKey> = []
    private(set) var pocketLookups: [ChipPublicKey] = []

    func cards(of account: String) async throws -> [AccountCard] { members.map { AccountCard(publicKey: $0, curve: .secp256k1) } }

    private(set) var balanceReads: [String] = []

    func balances(of address: String) async throws -> [AssetAmount] {
        balanceReads.append(address)
        guard let found = balances[address] else { throw URLError(.timedOut) }
        return found
    }

    func pocket(of card: ChipPublicKey) async throws -> String? {
        pocketLookups.append(card)
        if unreadablePockets.contains(card) { throw URLError(.timedOut) }
        return pockets[card]
    }

    func tokenID(of card: ChipPublicKey) async throws -> UInt32 {
        guard let token = tokens[card] else { throw URLError(.timedOut) }
        return token
    }
}

@MainActor
private final class FakeOracle: PriceOracle {
    let prices: [String: Decimal]
    private(set) var requested: [Set<String>] = []

    init(prices: [String: Decimal]) {
        self.prices = prices
    }

    func usdPrices(for codes: Set<String>) async -> [String: Decimal] {
        requested.append(codes)
        return prices.filter { codes.contains($0.key) }
    }
}

/// Tranche 2, phase 5, étape 7 : les CETES comptent dans le total du Wallet au prix indicatif d'Etherfuse ; prix
/// indisponible → la règle actuelle (pas de total partiel). Jamais demandés à Reflector.
struct CetesWalletTests {
    private static let account = Fixture.account
    private static let bond = IntegrationConfig.Stablebond(code: "CETES", contract: CetesAssetTests.cetes)
    private static let price = StablebondPrice(code: "CETES", usd: Decimal(string: "0.05")!, currency: "MXN", fiat: 1, asOf: .now)

    @MainActor private func snapshot(_ result: StablebondPriceResult) async throws -> (WalletSnapshot, FakeOracle, MockStablebondPricing) {
        let chain = FakeWalletChain()
        chain.balances = [Self.account: [
            AssetAmount(code: "XLM", amount: 100), AssetAmount(code: "USDC", amount: 10), AssetAmount(code: "CETES", amount: 200),
        ]]
        let oracle = FakeOracle(prices: ["XLM": Decimal(string: "0.25")!, "USDC": 1, "USD": 1])
        let pricing = MockStablebondPricing(result: result)
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: Self.account, cards: [])
        var source = ChainWalletDataSource(
            session: AppSession(store: InMemoryLocalWalletStore(wallet), config: .testnet), chain: chain, oracle: oracle
        )
        source.stablebondPrices = StablebondWalletPrices(bonds: [Self.bond], pricing: pricing)
        return (try await source.fetchWallet(), oracle, pricing)
    }

    @Test("Prix d'Etherfuse : 200 CETES × 0,05 $ = 10 $ dans le total (25 + 10 + 10 = 45 $) ; prix indisponible : pas de total partiel")
    @MainActor func countedOrNoPartialTotal() async throws {
        let (snapshot, oracle, pricing) = try await snapshot(.price(Self.price))
        #expect(snapshot.usdPrices["CETES"] == Decimal(string: "0.05"))
        #expect(snapshot.money.value(snapshot.allAssets) == 45)
        #expect(pricing.calls == 1)
        #expect(oracle.requested.count == 1)

        let (unavailable, _, _) = try await self.snapshot(.unavailable("down"))
        #expect(unavailable.usdPrices["CETES"] == nil)
        #expect(unavailable.money.value(unavailable.allAssets) == nil)
    }

    @Test("Page d'un tiroir : CETES n'est pas une tuile « READY » mais une tuile d'épargne ; le tiroir n'est pas vide")
    func drawerTiles() {
        let snapshot = WalletSnapshot(
            currency: .usd, main: DrawerBalance(assets: []), cards: [], weeklyChange: nil,
            usdPrices: ["USDC": 1, "CETES": Decimal(string: "0.05")!], fetchedAt: .now
        )
        let content = DrawerDetailModel.content(
            DrawerBalance(assets: [AssetAmount(code: "USDC", amount: 10), AssetAmount(code: "CETES", amount: 200)]),
            snapshot: snapshot, signers: [], address: Self.account
        )
        #expect(content.assets.map(\.code) == ["USDC"])
        #expect(content.savings.map(\.code) == ["CETES"])
        let onlyCetes = DrawerDetailModel.content(
            DrawerBalance(assets: [AssetAmount(code: "CETES", amount: 200)]), snapshot: snapshot, signers: [], address: Self.account
        )
        #expect(!onlyCetes.isEmpty, "Des CETES seuls : Swap reste possible")
    }
}
