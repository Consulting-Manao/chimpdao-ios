import Foundation
import SwiftUI
import Testing
@testable import ChimpDAO

/// Retours du call avec Pamphile (2026-10-01), thème 3 : les sons.
struct PersonalityTests {
    @Test("Réglage « Sounds » : activé par défaut, gardé, remis à zéro par « Erase everything »")
    func soundsPreference() {
        let store = InMemoryPreferencesStore()
        let preferences = AppPreferences(store: store)
        #expect(preferences.soundsEnabled)
        preferences.soundsEnabled = false
        #expect(store.values[.sounds] == "off")
        #expect(!AppPreferences(store: store).soundsEnabled, "Relu au prochain lancement")
        preferences.reset()
        #expect(preferences.soundsEnabled)
        #expect(store.values.isEmpty)
    }

    @Test("Tous les sons sont dans l'app (.caf), avec la licence de leurs packs")
    func soundFiles() {
        for sound in ChimpSound.allCases {
            for name in sound.fileNames { #expect(Bundle.main.url(forResource: name, withExtension: "caf") != nil, "\(name)") }
        }
        #expect(Bundle.main.url(forResource: "stream", withExtension: "caf") != nil, "Le ruisseau de la page Licenses")
        #expect(ThirdPartyLicense.all.first { $0.id == "sounds" }?.text()?.contains("Creative Commons Zero") == true)
        let attribution = ThirdPartyLicense.all.first { $0.id == "nature-sounds-pack" }?.text() ?? ""
        #expect(attribution.contains("Antoine Goumain") && attribution.contains("CC BY 4.0") && attribution.contains("Changes"),
                "CC BY 4.0 : l'auteur, la licence et les modifications sont cités")
    }

    @Test("Froissements : au plus un toutes les 0,4 s, jamais dans les 0,8 s après un son utile ; un oiseau une fois sur 25")
    func rustleRules() {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(ChimpSoundPlayer.allowsRustle(now: now, lastRustle: .distantPast, lastUseful: .distantPast))
        #expect(!ChimpSoundPlayer.allowsRustle(now: now, lastRustle: now.addingTimeInterval(-0.2), lastUseful: .distantPast))
        #expect(ChimpSoundPlayer.allowsRustle(now: now, lastRustle: now.addingTimeInterval(-0.45), lastUseful: .distantPast))
        #expect(!ChimpSoundPlayer.allowsRustle(now: now, lastRustle: .distantPast, lastUseful: now.addingTimeInterval(-0.5)),
                "Un froissement ne couvre jamais money, error, une touche…")
        #expect(ChimpSoundPlayer.rustleSound(roll: 0) == .bird)
        #expect((1..<ChimpSoundPlayer.birdOdds).allSatisfy { ChimpSoundPlayer.rustleSound(roll: $0) == .leaves })
        #expect(ChimpSound.leaves.isAmbient && ChimpSound.bird.isAmbient && ChimpSound.branch.isAmbient)
        #expect(!ChimpSound.money.isAmbient && !ChimpSound.tap.isAmbient)
    }

    @Test("Sons des parcours : Envoyer (signé, parti, rien n'est parti, mauvaise carte) et l'ajout de carte (avance, souci)")
    func flowSounds() {
        #expect(SendFlowModel.Stage.sending(.checking).sound == .confirmation)
        #expect(SendFlowModel.Stage.finished(.nothingSent).sound == .error)
        #expect(SendFlowModel.Stage.finished(.waiting(until: .now)).sound == .error)
        #expect(SendFlowModel.Stage.wrongCard(WrongCard(reason: .notYours, tapped: nil, needed: nil), retry: .tapToSign).sound == .hurt)
        #expect(SendFlowModel.Stage.finished(.notConfirmed).sound == nil, "Envoyé, pas encore confirmé : ni victoire ni erreur")
        #expect(SendFlowModel.Stage.idle.sound == nil)
        #expect(SendFlowModel.Stage.enteringPin.sound == nil)
        // Ajout de carte : un tap réussi fait avancer, la carte ajoutée ; jamais en reculant ; mauvaise carte ou souci.
        #expect(AddCardFlowView.sound(from: .tapNew, to: .nameCard) == .confirmation)
        #expect(AddCardFlowView.sound(from: .confirm, to: .unlockCode) == .confirmation)
        #expect(AddCardFlowView.sound(from: .member, to: .adding) == .confirmation)
        #expect(AddCardFlowView.sound(from: .adding, to: .done) == .confirmation)
        #expect(AddCardFlowView.sound(for: .isTheNewCard) == .hurt)
        #expect(AddCardFlowView.sound(for: .notTheChosenCard("Jungle")) == .hurt)
        #expect(AddCardFlowView.sound(for: .network) == .error)
        #expect(AddCardFlowView.sound(from: .nameCard, to: .tapNew) == nil)
        #expect(AddCardFlowView.sound(from: .nameCard, to: .pin) == nil)
    }
}
