import Foundation
import Testing
@testable import ChimpDAO

/// B1 · page d'un tiroir (Main ou le wallet d'une carte) : soldes par actif, cartes qui signent, adresse, actions
/// pré-remplies depuis ce tiroir, panneau du total (prêt / qui pousse), historique filtré sans toucher au filtre de
/// l'onglet Activity.
@MainActor
struct DrawerDetailTests {
    private let account = Fixture.account
    private let k1 = Fixture.infineonKey.hex
    private let r1 = Fixture.duoxKey.hex

    private func snapshot(prices: [String: Decimal] = ["XLM": Decimal(string: "0.25")!, "USDC": 1], cardAssets: [AssetAmount]? = nil) -> WalletSnapshot {
        WalletSnapshot(
            currency: .usd,
            main: DrawerBalance(assets: [AssetAmount(code: "XLM", amount: 800), AssetAmount(code: "USDC", amount: 620)]),
            cards: [
                CardBalance(id: k1, number: "0007", name: "Card", color: .jungle,
                            assets: cardAssets ?? [AssetAmount(code: "XLM", amount: 250), AssetAmount(code: "USDC", amount: 0)],
                            pocket: "CPOCKET7", tokenID: 7, chip: .infineon2Go),
                CardBalance(id: r1, number: "0913", name: "Card", color: .jungle, assets: [], pocket: "CPOCKET913", tokenID: 913, chip: .duox),
            ],
            weeklyChange: nil,
            usdPrices: prices,
            fetchedAt: .now
        )
    }

    private func model(_ selection: DrawerSelection, snapshot: WalletSnapshot? = nil, clipboard: AddressClipboard = RecordingClipboard()) async -> DrawerDetailModel {
        let session = AppSession(store: InMemoryLocalWalletStore(LocalWallet(
            firstName: "Barth", tourSeen: true,
            account: SavedAccount(address: account, cards: [
                SavedCard(publicKey: k1, chip: "infineon2Go", tokenID: 7, pocket: "CPOCKET7", name: "Banana", color: "banana"),
            ])
        )), config: .testnet)
        let wallet = WalletViewModel(dataSource: FixedWallet(snapshot: snapshot ?? self.snapshot()))
        await wallet.refresh()
        return DrawerDetailModel(selection: selection, wallet: wallet, session: session, clipboard: clipboard, copiedDuration: .zero)
    }

    @Test("Main (B2) : total en dollars, actifs non nuls avec leur valeur, toutes les cartes du compte signent, adresse du compte")
    func mainContent() async throws {
        let model = await model(.main)
        let content = try #require(model.content)
        #expect(content.total == Decimal(820).formatted(.currency(code: "USD").presentation(.narrow)))
        #expect(content.assets.map(\.code) == ["XLM", "USDC"])
        #expect(content.assets.first?.amount == SendAsset.xlm.formattedWithCode(800))
        #expect(content.assets.first?.value == Decimal(200).formatted(.currency(code: "USD").presentation(.narrow)), "Ligne N1b : « $200.00 » (maquette B1)")
        #expect(content.signers.first?.number == "0007", "Numéro pour le plateau des cartes")
        #expect(content.signers.map(\.name) == ["Banana", "Card"], "Nom du téléphone, sinon celui du Wallet")
        #expect(content.signers.first?.color == .banana)
        #expect(content.address == account)
        #expect(!content.isEmpty)
        #expect(model.selection.drawerID == "main")
    }

    @Test("Wallet d'une carte (B3) : seulement cette carte signe, adresse de sa Pocket, actif à zéro masqué")
    func cardContent() async throws {
        let model = await model(.card(k1))
        let content = try #require(model.content)
        #expect(content.assets.map(\.code) == ["XLM"])
        #expect(content.signers.map(\.name) == ["Banana"])
        #expect(content.address == "CPOCKET7")
        #expect(model.cardName == "Banana")
        #expect(model.cardColor == .banana)
        #expect(model.card?.number == "0007")
        #expect(model.cardCount == 2)
        #expect(model.selection.drawerID == k1)
    }

    @Test("Wallet vide : état vide (Send et Move n'ont pas de sens) ; carte que le compte ne liste plus : l'écran le dit, sans soldes")
    func emptyAndMissingDrawers() async throws {
        let model = await model(.card(r1))
        let content = try #require(model.content)
        #expect(content.assets.isEmpty)
        #expect(content.isEmpty)

        let missing = await self.model(.card("04dead"))
        #expect(missing.isMissing)
        #expect(missing.content == nil)
    }

    @Test("Prix du XLM absent : total par actif, pas de valeur en dollars pour le XLM")
    func missingPrice() async throws {
        let model = await model(.main, snapshot: snapshot(prices: ["USDC": 1]))
        let content = try #require(model.content)
        #expect(content.total == WalletViewModel.assetText([AssetAmount(code: "XLM", amount: 800), AssetAmount(code: "USDC", amount: 620)]))
        #expect(content.assets.first { $0.code == "XLM" }?.value == nil)
        #expect(content.assets.first { $0.code == "USDC" }?.value != nil)
    }

    @Test("Actions depuis un tiroir : « Copy » rend l'adresse complète puis « Copied! », « Rename » ouvre cette carte, Send et Move partent de ce tiroir (Move vers Main, tiroir disparu : Main), Receive choisit ce tiroir")
    func actionsFromADrawer() async {
        let clipboard = RecordingClipboard()
        let card = await model(.card(k1), clipboard: clipboard)
        card.copyAddress()
        #expect(clipboard.copied == ["CPOCKET7"])
        #expect(card.isCopied)

        let settings = card.makeRenameModel()
        #expect(settings?.editingCard?.id == k1)
        #expect(settings?.editedName == "Banana")
        #expect(await model(.main).makeRenameModel() == nil)

        let send = SendFlowModel(service: MockSendService(delay: .zero, nfcDelay: .zero), initialDrawerID: "0421")
        await send.load()
        #expect(send.selectedDrawer?.id == "0421")

        let move = SendFlowModel(service: MockSendService(delay: .zero, nfcDelay: .zero), kind: .move, initialDrawerID: "0688")
        await move.load()
        #expect(move.selectedDrawer?.id == "0688")
        #expect(move.destinationDrawer?.id == "main")

        let unknown = SendFlowModel(service: MockSendService(delay: .zero, nfcDelay: .zero), initialDrawerID: "gone")
        await unknown.load()
        #expect(unknown.selectedDrawer?.id == "main", "Tiroir disparu : Main")

        let receive = ReceiveViewModel(dataSource: MockReceiveDataSource(delay: .zero), initialDrawerID: "0688")
        await receive.load()
        #expect(receive.selectedDrawer?.id == "0688")
    }

    @Test("Historique d'un tiroir : ses lignes seulement, le filtre de l'onglet Activity ne bouge pas")
    func drawerHistory() async {
        let source = FakeActivitySource()
        source.stored = AccountActivity(records: [
            ActivityViewModelTests.transfer("a", ActivityViewModelTests.jungle, ActivityViewModelTests.maya, "USDC", "25", ActivityViewModelTests.at(0, 14)),
            ActivityViewModelTests.transfer("b", ActivityViewModelTests.maya, ActivityViewModelTests.main, "USDC", "1", ActivityViewModelTests.at(0, 9)),
        ])
        let activity = ActivityViewModel(source: source, calendar: ActivityViewModelTests.calendar, now: { ActivityViewModelTests.now })
        await activity.refresh()
        let jungle = activity.tickets(for: .drawer(ActivityViewModelTests.jungle)).flatMap(\.rows).map(\.id)
        #expect(jungle == ["stellar:a"])
        #expect(activity.filter == .all)
        #expect(activity.tickets.flatMap(\.rows).count == 2)
        #expect(activity.isEmpty(for: .drawer(ActivityViewModelTests.banana)))
        #expect(!activity.isEmpty(for: .drawer(ActivityViewModelTests.jungle)))
    }

    // MARK: Panneau du total (B1)

    private func usd(_ value: Decimal, whole: Bool = false) -> String {
        DisplayMoney(currency: .usd, usdPrices: ["USD": 1]).text(value, style: whole ? .wholeWhenRound : .standard)
    }

    private let prices: DisplayMoney = DisplayMoney(currency: .usd, usdPrices: ["XLM": Decimal(string: "0.25")!, "USDC": 1])

    @Test("B1 panneau du total : ce qui pousse compte, rien ne pousse → barre toute jaune, tiroir vide → barre vide, sans prix pour une part jamais de total partiel")
    func split() {
        // Main : $820 prêts + $500 qui poussent, parts sans centimes quand c'est rond.
        let growing = DrawerDetailModel.split(
            ready: [AssetAmount(code: "USDC", amount: 620), AssetAmount(code: "XLM", amount: 800)],
            growing: [AssetAmount(code: "XLM", amount: 2000)],
            money: prices
        )
        #expect(growing.total == usd(1320))
        #expect(growing.ready == usd(820, whole: true))
        #expect(growing.growing == usd(500, whole: true))
        #expect(growing.readyTotal == usd(820))
        #expect(growing.growingTotal == usd(500))
        #expect(growing.readyWeight == 820)
        #expect(growing.growingWeight == 500)

        let nothing = DrawerDetailModel.split(ready: [AssetAmount(code: "XLM", amount: 250)], growing: [], money: prices)
        #expect(nothing.total == usd(Decimal(string: "62.5")!))
        #expect(nothing.ready == usd(Decimal(string: "62.5")!, whole: true))
        #expect(nothing.growing == nil)
        #expect(nothing.growingTotal == nil)
        #expect(nothing.readyWeight > 0)
        #expect(nothing.growingWeight == 0)

        let empty = DrawerDetailModel.split(ready: [], growing: [], money: prices)
        #expect(empty.total == usd(0))
        #expect(empty.readyWeight == 0)
        #expect(empty.growingWeight == 0)

        let unpriced = DrawerDetailModel.split(
            ready: [AssetAmount(code: "XLM", amount: 800)],
            growing: [AssetAmount(code: "CETES", amount: 1820)],
            money: prices
        )
        #expect(unpriced.total == "\(WalletViewModel.assetText([AssetAmount(code: "XLM", amount: 800)])) · \(WalletViewModel.assetText([AssetAmount(code: "CETES", amount: 1820)]))")
        #expect(unpriced.ready == usd(200, whole: true), "La part prête a son prix : en dollars")
        #expect(unpriced.growing == WalletViewModel.assetText([AssetAmount(code: "CETES", amount: 1820)]))
        #expect(unpriced.readyWeight == 1)
        #expect(unpriced.growingWeight == 1)
    }
}
