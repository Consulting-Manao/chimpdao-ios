import Foundation
import Testing
import UIKit
@testable import ChimpDAO

/// Réglages du téléphone (I2) : apparence, puis devise et Face ID. Gardés à part du `LocalWallet`.
struct PreferencesTests {
    @Test("Look : « Auto » par défaut, qui suit l'iPhone ; changé depuis les réglages, enregistré et relu au lancement suivant ; une valeur inconnue redonne « Auto »")
    func look() {
        let store = InMemoryPreferencesStore()
        #expect(AppPreferences(store: store).look == .auto)
        #expect(ChimpLook.auto.interfaceStyle == .unspecified)
        #expect(ChimpLook.yellowBanana.interfaceStyle == .light)
        #expect(ChimpLook.jungleNight.interfaceStyle == .dark)

        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet, preferences: AppPreferences(store: store))
        SettingsModel(session: session, walletCards: []).look = .jungleNight
        #expect(session.preferences.look == .jungleNight)
        #expect(store.values[.look] == "jungleNight")
        #expect(AppPreferences(store: store).look == .jungleNight, "Relu au lancement suivant")

        #expect(AppPreferences(store: InMemoryPreferencesStore([.look: "neon"])).look == .auto)
    }

    @Test("Fenêtre « testnet » du premier lancement : à valider une fois, gardée pour les lancements suivants")
    func testnetNotice() {
        let store = InMemoryPreferencesStore()
        let preferences = AppPreferences(store: store)
        #expect(!preferences.hasAcceptedTestnetNotice, "Montrée au premier lancement")
        preferences.hasAcceptedTestnetNotice = true
        #expect(store.values[.testnetNotice] == "accepted")
        #expect(AppPreferences(store: store).hasAcceptedTestnetNotice, "Plus jamais ensuite")
    }

    @Test("« Erase everything on this phone » remet les réglages par défaut et fait revenir la fenêtre « testnet »")
    func eraseResetsPreferences() throws {
        let store = InMemoryPreferencesStore()
        let preferences = AppPreferences(store: store)
        preferences.look = .jungleNight
        preferences.hasAcceptedTestnetNotice = true
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet, preferences: preferences)
        try session.eraseEverything()
        #expect(preferences.look == .auto)
        #expect(!preferences.hasAcceptedTestnetNotice)
        #expect(store.values.isEmpty)
    }
}
