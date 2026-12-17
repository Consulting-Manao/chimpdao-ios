import Foundation
import Testing
import UIKit
@testable import ChimpDAO

/// Réglages de base (I2) : nom et couleur des cartes, prénom, « Disconnect this phone ». Données du téléphone seulement.
struct SettingsTests {
    private let account = Fixture.otherAccount
    private let k1 = MockChipReader.secp256k1Key.hex
    private let r1 = MockChipReader.p256Key.hex

    private func session(_ wallet: LocalWallet) -> (AppSession, InMemoryLocalWalletStore) {
        let store = InMemoryLocalWalletStore(wallet)
        return (AppSession(store: store, config: .testnet), store)
    }

    private var namedWallet: LocalWallet {
        LocalWallet(
            firstName: "Barth", tourSeen: true,
            account: SavedAccount(address: account, cards: [
                SavedCard(publicKey: k1, chip: "infineon2Go", tokenID: 7, pocket: "CPOCKET7", name: "Banana", color: "banana"),
            ]),
            cardHints: [CardHint(key: k1, account: account, at: Date(timeIntervalSince1970: 1))]
        )
    }

    /// Carte lue par le Wallet que ce téléphone ne connaît pas (ajoutée ailleurs), P-256.
    private var duoxFromWallet: CardBalance {
        CardBalance(id: r1, number: "0913", name: "Card", color: .jungle, assets: [], pocket: "CPOCKET913", tokenID: 913, chip: .duox)
    }

    @Test("Liste des cartes : l'ordre du Wallet, noms et couleurs du téléphone, « Card » sinon ; sans Wallet, celles du téléphone ; la puce vient de la courbe")
    func cardList() {
        let (session, _) = session(namedWallet)
        let banana = CardBalance(id: k1, number: "0007", name: "Banana", color: .banana, assets: [], pocket: "CPOCKET7", tokenID: 7, chip: .infineon2Go)
        let model = SettingsModel(session: session, walletCards: [duoxFromWallet, banana])
        #expect(model.cards.map(\.id) == [r1, k1])
        #expect(model.cards[0].displayName == "Card")
        #expect(model.cards[1].displayName == "Banana" && model.cards[1].color == .banana)

        let withoutWallet = SettingsModel(session: session, walletCards: [])
        #expect(withoutWallet.cards.map(\.id) == [k1])
        #expect(withoutWallet.cards[0].number == "0007")

        #expect(AccountCard(publicKey: MockChipReader.secp256k1Key, curve: .secp256k1).chip == .infineon2Go)
        #expect(AccountCard(publicKey: MockChipReader.p256Key, curve: .p256).chip == .duox)
    }

    @Test("« Sounds » (tête de Chimpy) : un toucher coupe, un autre réactive ; gardé dans les préférences ; les deux têtes sont dans l'app")
    func soundsSetting() {
        let (session, _) = session(namedWallet)
        let model = SettingsModel(session: session, walletCards: [])
        #expect(model.soundsEnabled)
        model.soundsEnabled.toggle()
        #expect(!model.soundsEnabled)
        #expect(!session.preferences.soundsEnabled)
        model.soundsEnabled.toggle()
        #expect(session.preferences.soundsEnabled)
        #expect(UIImage(named: "ChimpySoundOn") != nil)
        #expect(UIImage(named: "ChimpySoundOff") != nil)
    }

    @Test("Modifier une carte : nom et couleur d'une carte connue, enregistrement d'une carte inconnue, dessin du NFT, noms refusés")
    func editCard() throws {
        let (session, store) = session(namedWallet)

        // Une carte connue : nom et couleur changés, le reste gardé ; nom vide ou trop long refusé.
        let model = SettingsModel(session: session, walletCards: [])
        model.edit(model.cards[0])
        #expect(!model.canSaveCard, "Rien n'a changé")
        model.editedName = "   "
        #expect(!model.canSaveCard)
        model.editedName = String(repeating: "a", count: 21)
        #expect(!model.canSaveCard)
        #expect(!model.saveCard())
        model.editedName = "  Jungle "
        model.editedColor = .leaf
        #expect(model.saveCard())
        let saved = try #require(store.wallet.account?.cards.first)
        #expect(saved.name == "Jungle" && saved.color == "leaf")
        #expect(saved.tokenID == 7 && saved.pocket == "CPOCKET7" && saved.chip == "infineon2Go")
        #expect(model.editingCard == nil)

        // Le dessin du NFT : enregistré, la couleur est gardée dessous, et on peut revenir au dessin.
        model.edit(try #require(model.cards.first))
        #expect(model.editedUsesDesign, "Une carte prend son dessin tant qu'on n'a rien choisi")
        model.editedUsesDesign = false
        #expect(model.canSaveCard, "Changer d'allure suffit, même sans toucher au nom")
        #expect(model.saveCard())
        #expect(store.wallet.account?.cards.first?.usesDesign == false, "La couleur choisie est écrite : elle ne retombe pas sur le dessin")
        #expect(store.wallet.account?.cards.first?.color == "leaf", "La couleur reste choisie dessous : elle revient telle quelle")
        model.edit(try #require(model.cards.first))
        #expect(!model.editedUsesDesign)
        model.editedUsesDesign = true
        #expect(model.canSaveCard)
        #expect(model.saveCard())
        #expect(store.wallet.account?.cards.first?.usesDesign == true)

        // Une carte que le téléphone ne connaissait pas : enregistrée avec sa puce, son NFT et son wallet.
        let unknown = SettingsModel(session: session, walletCards: [duoxFromWallet])
        unknown.edit(try #require(unknown.cards.first { $0.id == r1 }))
        unknown.editedName = "Leaf"
        // Une pastille de couleur touchée : le dessin, choisi par défaut, ne l'est plus.
        unknown.editedColor = .leaf
        unknown.editedUsesDesign = false
        #expect(unknown.saveCard())
        let added = try #require(store.wallet.account?.cards.first { $0.publicKey == r1 })
        #expect(added == SavedCard(publicKey: r1, chip: "duox", tokenID: 913, pocket: "CPOCKET913", name: "Leaf", color: "leaf", usesDesign: false))
        #expect(store.wallet.account?.cards.count == 2)
    }

    @Test("Un téléphone qui a enregistré ses cartes sans ce choix les relit : elles prennent leur dessin")
    func oldFileTakesDesign() throws {
        let old = Data(#"{"publicKey":"\#(k1)","chip":"infineon2Go","tokenID":7,"name":"Jungle","color":"jungle"}"#.utf8)
        let card = try JSONDecoder().decode(SavedCard.self, from: old)
        #expect(card.usesDesign == nil)
        let (session, _) = session(namedWallet)
        let model = SettingsModel(session: session, walletCards: [])
        #expect(model.cards[0].usesDesign)
    }

    @Test("Prénom : modifié sur le téléphone")
    func firstName() {
        let (session, store) = session(namedWallet)
        let model = SettingsModel(session: session, walletCards: [])
        model.editFirstName()
        #expect(model.editedFirstName == "Barth")
        #expect(!model.canSaveFirstName)
        model.editedFirstName = "Léo"
        model.saveFirstName()
        #expect(store.wallet.firstName == "Léo")
        #expect(!model.isEditingFirstName)
    }

    @Test("Disconnect this phone puis reconnexion : le prénom et les noms des cartes sont gardés, chaque compte retrouve les siens, dans les deux sens")
    func disconnectAndReconnect() throws {
        var wallet = namedWallet
        wallet.account?.cards.append(SavedCard(publicKey: r1, chip: "duox", tokenID: 913, pocket: "CPOCKET913", name: "Leaf", color: "leaf"))
        let (session, store) = session(wallet)
        let model = SettingsModel(session: session, walletCards: [])
        #expect(!model.hasPendingPayment)
        model.disconnect()
        #expect(store.wallet.account == nil)
        #expect(store.wallet.firstName == nil, "Le prénom part avec le compte fermé")
        var closed = wallet.account!
        closed.firstName = "Barth"
        #expect(store.wallet.disconnectedAccounts == [closed])
        #expect(store.wallet.cardHints == wallet.cardHints)
        #expect(store.wallet.tourSeen)
        #expect(session.showsOnboarding)

        // Un autre compte : ses noms ne viennent pas du compte fermé, qui reste gardé, et son prénom reste le sien.
        let other = "CBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
        try session.signIn(account: other, card: SavedCard(publicKey: r1, chip: "duox", tokenID: 9, pocket: nil, name: "Pinky", color: "pink"), firstName: "Léo")
        #expect(store.wallet.account?.cards.map(\.name) == ["Pinky"])
        #expect(store.wallet.firstName == "Léo")
        #expect(store.wallet.disconnectedAccounts?.first?.firstName == "Barth")

        // Retour au premier compte : toutes ses cartes retrouvent leur nom et leur couleur, le compte fermé est retiré.
        try session.disconnect()
        try session.signIn(account: account, card: SavedCard(publicKey: k1, chip: "infineon2Go", tokenID: 7, pocket: "CPOCKET7", name: nil, color: nil))
        #expect(store.wallet.account == wallet.account)
        #expect(store.wallet.firstName == "Barth")
        #expect(store.wallet.disconnectedAccounts?.map(\.address) == [other])

        try session.disconnect()
        try session.signIn(account: other, card: SavedCard(publicKey: r1, chip: "duox", tokenID: 9, pocket: nil, name: nil, color: nil))
        #expect(store.wallet.firstName == "Léo")
        #expect(store.wallet.account?.cards.first?.name == "Pinky")
    }

    @Test("Fichier de la version précédente (prénom resté au niveau du téléphone) : il ne revient qu'au dernier compte fermé")
    func legacyFirstName() {
        let other = "CBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
        let legacy = LocalWallet(firstName: "Barth", tourSeen: true, disconnectedAccounts: [
            SavedAccount(address: account, cards: []), SavedAccount(address: other, cards: []),
        ])
        #expect(legacy.firstName(for: account) == "Barth")
        #expect(legacy.firstName(for: other) == nil)
        #expect(legacy.firstName(for: "CUNKNOWN") == nil)
    }

    // MARK: Session « Avant TestFlight », étape 2

    @Test("Erase everything on this phone : compte, comptes ouverts et fermés, indices, visite et historique effacés ; retour à A1")
    func eraseEverything() throws {
        var wallet = namedWallet
        wallet.disconnectedAccounts = [SavedAccount(address: "CBBBB", cards: [], firstName: "Léo")]
        wallet.otherAccounts = [SavedAccount(address: "CCCCC", cards: [], firstName: "Shop")]
        let activity = InMemoryActivityStore()
        try activity.update(account) { $0.records = [ActivityRecord(id: "stellar:a", event: .transfer, hash: "a", from: account, to: "G", assetCode: "XLM", amount: 1, at: .now, isLocal: true)] }
        let store = InMemoryLocalWalletStore(wallet)
        let session = AppSession(store: store, config: .testnet, activity: activity)
        let model = SettingsModel(session: session, walletCards: [])
        model.eraseEverything()
        #expect(model.saveError == nil)
        #expect(store.wallet == LocalWallet())
        #expect(session.wallet == LocalWallet())
        #expect(activity.log == ActivityLog())
        #expect(session.showsOnboarding)
        #expect(!session.wallet.tourSeen, "La visite sera reproposée")
    }

    @Test("Fichiers du téléphone : l'effacement retire aussi les copies mises de côté (.unreadable)")
    func fileErase() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let walletStore = try FileLocalWalletStore(network: .testnet, directory: directory)
        let activityStore = try FileActivityStore(network: .testnet, directory: directory)
        try walletStore.save(namedWallet)
        try activityStore.save(ActivityLog())
        for url in [walletStore.fileURL, activityStore.fileURL] {
            try Data("x".utf8).write(to: url.appendingPathExtension("unreadable"))
        }
        try walletStore.erase()
        try activityStore.erase()
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "ChimpDAO").path)
        #expect(left.isEmpty)
        try walletStore.erase()
    }

    @Test("Licences : le texte de chaque composant tiers est dans l'app")
    func licenses() {
        for item in ThirdPartyLicense.all {
            #expect(item.text()?.isEmpty == false, "\(item.file).txt manque")
        }
        #expect(ThirdPartyLicense.all.first { $0.name == "stellar-ios-mac-sdk" }?.text()?.contains("Apache License") == true)
    }
}
