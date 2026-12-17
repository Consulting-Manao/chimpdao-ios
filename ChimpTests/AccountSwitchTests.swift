import Foundation
import Testing
@testable import ChimpDAO

/// Plusieurs comptes sur un téléphone (I6 « Switch account », session « Réglages », point 3).
struct AccountSwitchTests {
    private let leo = Fixture.otherAccount
    private let shop = "CCDO6JSHOPACCOUNTXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXDDYB"
    private let k1 = MockChipReader.secp256k1Key.hex
    private let r1 = MockChipReader.p256Key.hex

    private func card(_ key: String, name: String) -> SavedCard {
        SavedCard(publicKey: key, chip: "infineon2Go", tokenID: 7, pocket: "CPOCKET", name: name, color: "banana")
    }

    /// Léo affiché, Shop ouvert à côté.
    private var twoAccounts: LocalWallet {
        LocalWallet(
            firstName: "Léo", tourSeen: true,
            account: SavedAccount(address: leo, cards: [card(k1, name: "Banana")]),
            otherAccounts: [SavedAccount(address: shop, cards: [card(r1, name: "Till")], firstName: "Shop")]
        )
    }

    private func session(_ wallet: LocalWallet) -> (AppSession, InMemoryLocalWalletStore) {
        let store = InMemoryLocalWalletStore(wallet)
        return (AppSession(store: store, config: .testnet), store)
    }

    private var pending: PendingSend {
        PendingSend(
            trace: PaymentTrace(token: "t", from: leo, destination: shop, units: 1, nonce: 1, preparedAtLedger: 1, expirationLedger: 121),
            recipient: shop, recipientName: nil, drawerTitle: "Main account", asset: "usdc", amount: 1, signedAt: .distantPast
        )
    }

    // MARK: Fichier local

    @Test("Un fichier écrit avant les autres comptes reste lisible")
    func oldFileStillReadable() throws {
        let json = #"{"version":1,"tourSeen":true,"cardHints":[],"account":{"address":"\#(leo)","cards":[]}}"#
        let wallet = try FileLocalWalletStore.decoder.decode(LocalWallet.self, from: Data(json.utf8))
        #expect(wallet.otherAccounts == nil && wallet.openAccounts.map(\.address) == [leo])
    }

    // MARK: Changer de compte

    @Test("Comptes ouverts et changement de compte : le compte affiché d'abord, un compte fermé absent ; le compte quitté reste ouvert en tête des autres ; « + Add an account » aussi")
    func openAccountsAndSwitch() throws {
        var closed = twoAccounts
        closed.disconnectedAccounts = [SavedAccount(address: "CCLOSED", cards: [])]
        #expect(closed.openAccounts.map(\.address) == [leo, shop])
        #expect(closed.openAccounts.map(\.firstName) == ["Léo", "Shop"])
        #expect(closed.firstName(for: shop) == "Shop")
        #expect(closed.knownAccount(shop)?.cards.first?.name == "Till")
        #expect(closed.knownAccount("CCLOSED") != nil && closed.otherAccount("CCLOSED") == nil)
        #expect(LocalWallet().openAccounts.isEmpty)

        let (session, store) = session(twoAccounts)
        try session.switchAccount(to: shop)
        #expect(store.wallet.account?.address == shop && store.wallet.firstName == "Shop")
        #expect(store.wallet.account?.firstName == nil)
        #expect(store.wallet.otherAccounts?.map(\.address) == [leo])
        #expect(store.wallet.otherAccounts?.first?.firstName == "Léo")
        #expect(store.wallet.otherAccounts?.first?.cards.first?.name == "Banana")
        try session.switchAccount(to: leo)
        #expect(store.wallet.account?.address == leo && store.wallet.firstName == "Léo")
        #expect(throws: AppSession.SettingsError.unknownAccount) { try session.switchAccount(to: "CUNKNOWN") }

        let (single, singleStore) = self.session(LocalWallet(
            firstName: "Léo", tourSeen: true, account: SavedAccount(address: leo, cards: [card(k1, name: "Banana")])
        ))
        try single.signIn(account: shop, card: card(r1, name: "Till"), firstName: "Shop")
        #expect(singleStore.wallet.account?.address == shop && singleStore.wallet.firstName == "Shop")
        #expect(singleStore.wallet.otherAccounts?.map(\.address) == [leo])
        #expect(singleStore.wallet.otherAccounts?.first?.firstName == "Léo")
    }

    /// Un paiement qui attend son issue fige les comptes : tous les chemins qui quitteraient le compte affiché sont refusés,
    /// rien n'est effacé, l'historique reste.
    @Test("Un paiement en attente fige les comptes : changer, se reconnecter, ajouter, disconnect et erase sont refusés, rien ne change")
    func pendingPaymentFreezesTheAccounts() throws {
        var wallet = twoAccounts
        wallet.pendingSend = pending
        let activity = InMemoryActivityStore()
        try activity.update(leo) { $0.records = [ActivityRecord(id: "stellar:a", event: .transfer, hash: "a", from: leo, to: "G", assetCode: "XLM", amount: 1, at: .now, isLocal: true)] }
        let store = InMemoryLocalWalletStore(wallet)
        let session = AppSession(store: store, config: .testnet, activity: activity)

        #expect(throws: AppSession.SettingsError.pendingPayment) { try session.switchAccount(to: self.shop) }
        #expect(throws: AppSession.SettingsError.pendingPayment) {
            try session.signIn(account: "CNEWACCOUNT", card: self.card(self.r1, name: "Till"))
        }

        let model = SettingsModel(session: session, walletCards: [])
        model.switchAccount(to: shop)
        #expect(model.isShowingPendingNotice)
        model.isShowingPendingNotice = false
        model.addAccount()
        #expect(model.isShowingPendingNotice && !model.isAddingAccount)

        #expect(model.hasPendingPayment)
        model.disconnect()
        #expect(model.saveError != nil)
        let erasing = SettingsModel(session: session, walletCards: [])
        erasing.eraseEverything()
        #expect(erasing.saveError != nil)

        #expect(store.wallet == wallet)
        #expect(activity.log.accounts[leo]?.records.count == 1)
        #expect(!session.showsOnboarding)
    }

    // MARK: Disconnect

    @Test("Disconnect avec plusieurs comptes : le compte affiché se ferme, le suivant s'affiche")
    func disconnectOpensNextAccount() throws {
        let (session, store) = session(twoAccounts)
        try session.disconnect()
        #expect(store.wallet.account?.address == shop && store.wallet.firstName == "Shop")
        #expect(store.wallet.otherAccounts == nil)
        #expect(store.wallet.disconnectedAccounts?.map(\.address) == [leo])
        #expect(store.wallet.disconnectedAccount(leo)?.firstName == "Léo")
        #expect(!session.showsOnboarding)

        try session.disconnect()
        #expect(store.wallet.account == nil && store.wallet.firstName == nil)
        #expect(store.wallet.disconnectedAccounts?.map(\.address) == [shop, leo])
        #expect(session.showsOnboarding)
    }

    // MARK: « + Add an account » (A2 à la racine)

    private func addAccountModel(
        wallet: LocalWallet, reader: MockChipReader.Scenario = .infineon, scenario: MockOnboardingService.Scenario = .member
    ) -> (OnboardingModel, InMemoryLocalWalletStore) {
        let (session, store) = session(wallet)
        let model = OnboardingModel(
            session: session, reader: MockChipReader(scenario: reader, delay: .zero),
            service: MockOnboardingService(scenario: scenario, delay: .zero), signer: MockChipSigner(delay: .zero),
            mode: .addAccount, makeSetup: { _ in throw CancellationError() }
        )
        return (model, store)
    }

    private let member = MockOnboardingService.memberAccount

    @Test("« + Add an account » par une carte : inconnue (PIN), connue sans PIN, déjà ouverte, celle du compte affiché, neuve ou orpheline")
    func addAccountByCard() async throws {
        // Un compte inconnu : reconnexion habituelle (PIN d'une Infineon), rien n'est ouvert avant le PIN.
        let shopOnly = LocalWallet(firstName: "Shop", tourSeen: true, account: SavedAccount(address: shop, cards: []))
        let (unknown, unknownStore) = addAccountModel(wallet: shopOnly, reader: .infineonWithPIN)
        #expect(!unknown.isReturning)
        await unknown.scan()
        #expect(unknown.path == [.reconnectPIN])
        #expect(unknownStore.wallet.account?.address == shop)
        unknown.cancelReconnection()
        #expect(unknown.path.isEmpty && unknown.reconnection == nil)

        // Un compte fermé, sans PIN à vérifier : il s'ouvre, le compte affiché reste parmi les autres.
        var withClosed = shopOnly
        withClosed.disconnectedAccounts = [SavedAccount(address: member, cards: [card(k1, name: "Banana")], firstName: "Léo")]
        let (closed, closedStore) = addAccountModel(wallet: withClosed)
        await closed.scan()
        #expect(closedStore.wallet.account?.address == member && closedStore.wallet.firstName == "Léo")
        #expect(closedStore.wallet.otherAccounts?.map(\.address) == [shop])
        #expect(closedStore.wallet.disconnectedAccounts == nil)

        // Un compte déjà ouvert à côté : il s'affiche directement ; la carte du compte affiché : message.
        let withOther = LocalWallet(
            firstName: "Shop", tourSeen: true, account: SavedAccount(address: shop, cards: []),
            otherAccounts: [SavedAccount(address: member, cards: [], firstName: "Léo")]
        )
        let (known, knownStore) = addAccountModel(wallet: withOther, reader: .infineonWithPIN)
        await known.scan()
        #expect(known.path.isEmpty && knownStore.wallet.account?.address == member)
        let (again, _) = addAccountModel(wallet: knownStore.wallet)
        await again.scan()
        guard case .failed(let problem) = again.readingState else { Issue.record("\(again.readingState)"); return }
        #expect(problem.kind == .alreadyOpen)

        // Une carte neuve ou orpheline : « This card isn't in an account yet », rien ne change.
        for scenario in [MockOnboardingService.Scenario.fresh, .orphan] {
            let (model, store) = addAccountModel(wallet: shopOnly, scenario: scenario)
            await model.scan()
            guard case .failed(let problem) = model.readingState else { Issue.record("\(model.readingState)"); continue }
            #expect(problem.kind == .notInAnAccount)
            #expect(model.path.isEmpty && store.wallet == shopOnly)
        }
    }

    // MARK: Réglages

    private struct FixedSummaries: AccountSummaryReader {
        func summary(of account: SavedAccount) async throws -> AccountSummary {
            AccountSummary(cardCount: 2, total: "$312.40")
        }
    }

    @Test("I6 : le compte affiché d'abord (total du Wallet), les autres avec leur total lu sur la chaîne")
    func accountRows() async {
        let (session, _) = session(twoAccounts)
        let model = SettingsModel(session: session, walletCards: [], walletTotal: "$1,485.00", summaries: FixedSummaries())
        #expect(model.accountName == "Léo's account")
        #expect(model.hasSeveralAccounts)
        #expect(model.accountRows.map(\.total) == ["$1,485.00", nil])
        #expect(model.accountRows[1].cardCount == 1, "Avant la lecture : les cartes connues du téléphone")
        await model.loadAccountSummaries()
        #expect(model.accountRows.map(\.name) == ["Léo's account", "Shop's account"])
        #expect(model.accountRows.map(\.isCurrent) == [true, false])
        #expect(model.accountRows[1] == SettingsModel.AccountRow(id: shop, name: "Shop's account", cardCount: 2, total: "$312.40", isCurrent: false))
        #expect(AccountsSheet.detail(model.accountRows[1]) == "2 cards · $312.40")
        #expect(AccountsSheet.detail(model.accountRows[1], hidesAmounts: true) == "2 cards · ****", "L'œil fermé cache aussi les totaux des comptes")
        #expect(AccountsSheet.detail(SettingsModel.AccountRow(id: "x", name: "", cardCount: 1, total: nil, isCurrent: false)) == "1 card")
    }

    @Test("I6 : « + Add an account » ferme la feuille et ouvre la lecture ; changer de compte depuis les réglages ; « Disconnect » confirme après la feuille")
    func sheetActions() {
        let (session, store) = session(twoAccounts)
        let model = SettingsModel(session: session, walletCards: [])
        model.switchAccount(to: shop)
        #expect(store.wallet.account?.address == shop)
        model.switchAccount(to: leo)

        model.isShowingAccounts = true
        model.addAccount()
        #expect(!model.isShowingAccounts && model.isAddingAccount)
        #expect(model.makeAddAccountModel().mode == .addAccount)

        model.isShowingAccounts = true
        model.disconnectFromAccounts()
        #expect(!model.isShowingAccounts && !model.isConfirmingDisconnect)
        model.accountsSheetDismissed()
        #expect(model.isConfirmingDisconnect)
    }

    @Test("Nom d'un compte : son prénom, sinon la fin de son adresse ; un seul compte : pas de « plusieurs »")
    func accountName() {
        #expect(AccountName.text(firstName: "Léo", address: leo) == "Léo's account")
        #expect(AccountName.text(firstName: nil, address: leo) == "Account ···VVFR")
        let (single, _) = session(LocalWallet(firstName: "Léo", account: SavedAccount(address: leo, cards: [])))
        #expect(!SettingsModel(session: single, walletCards: []).hasSeveralAccounts)
    }
}
