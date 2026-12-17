import Foundation
import Testing
@testable import ChimpDAO

/// « Erase everything on this phone » efface vraiment tout (décision de Barth du 2026-10-19) : en plus du compte, de
/// l'historique et des réglages, l'historique de Grow et le dernier ledger vu par l'horloge.
/// `.serialized` : ces tests touchent les préférences partagées du téléphone.
@Suite(.serialized)
struct EraseEverythingTests {
    @Test("L'historique de Grow et le dernier ledger vu sont effacés, sans copie en mémoire qui le réécrive ; l'horloge en mémoire et les déverrouillages ratés du compte de frais sont oubliés")
    func growHistoryAndLedgerClock() throws {
        let defaults = UserDefaults.standard
        let pots = DefaultsPotHistoryStore()
        pots.record(PotReading(day: .now.addingTimeInterval(-86_400), value: 1), potID: "defindex:CTEST")
        defaults.set(Data("anchor".utf8), forKey: "ledgerClock.testnet")
        defaults.set(Data("anchor".utf8), forKey: "ledgerClock.mainnet")
        let clockBefore = LedgerClock.shared(for: .testnet)
        #expect(defaults.data(forKey: DefaultsPotHistoryStore.key) != nil)
        // Sinon, le même Main rouvert ici ne proposerait plus ses passkeys pour retrouver son compte de frais.
        FeeAccounts.unlockFailed.insert(ContractUpdateRunTests.account)

        // Comme `AppSession.live` : l'effacement complet du téléphone.
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet, erasePhoneData: { try PhoneData.eraseAll() })
        try session.eraseEverything()

        #expect(defaults.data(forKey: DefaultsPotHistoryStore.key) == nil)
        #expect(pots.readings("defindex:CTEST").isEmpty)
        #expect(defaults.data(forKey: "ledgerClock.testnet") == nil)
        #expect(defaults.data(forKey: "ledgerClock.mainnet") == nil)
        #expect(LedgerClock.shared(for: .testnet) !== clockBefore, "Une horloge neuve, repartie du repère de Config/")
        #expect(FeeAccounts.unlockFailed.isEmpty)

        pots.record(PotReading(day: .now, value: 2), potID: "defindex:CTEST")
        #expect(pots.readings("defindex:CTEST").map(\.value) == [2], "Seul le relevé d'après l'effacement : le magasin n'a pas de copie")
        try PhoneData.eraseAll()
    }

    @Test("Une session de test n'efface pas les préférences partagées (seule `AppSession.live` le fait)")
    func testSessionLeavesDefaults() throws {
        UserDefaults.standard.set(Data("x".utf8), forKey: DefaultsPotHistoryStore.key)
        try AppSession(store: InMemoryLocalWalletStore(), config: .testnet).eraseEverything()
        #expect(UserDefaults.standard.data(forKey: DefaultsPotHistoryStore.key) != nil)
        try PhoneData.eraseAll()
    }

    @Test("Effacé depuis le mainnet, le compte du testnet ne revient pas au lancement suivant (et inversement) ; toutes les préférences du domaine partent")
    func everyNetworkFilesAndTheWholeDomain() throws {
        let suite = "chimp.erase.test"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set("x", forKey: "anything")
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = directory.appending(path: "ChimpDAO")
        var wallet = LocalWallet()
        wallet.firstName = "Old"
        for network in [StellarNetwork.testnet, .mainnet] {
            try FileLocalWalletStore(network: network, directory: directory).save(wallet)
            try FileActivityStore(network: network, directory: directory).save(ActivityLog())
        }
        let session = AppSession(
            store: try FileLocalWalletStore(network: .mainnet, directory: directory), config: .testnet,
            erasePhoneData: { try PhoneData.eraseAll(defaults: defaults, domain: suite, files: folder) }
        )
        try session.eraseEverything()
        for network in [StellarNetwork.testnet, .mainnet] {
            #expect(try FileLocalWalletStore(network: network, directory: directory).load() == LocalWallet())
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(defaults.string(forKey: "anything") == nil)
    }
}
