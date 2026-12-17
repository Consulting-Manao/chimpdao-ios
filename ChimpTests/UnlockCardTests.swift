import Foundation
import Testing
@testable import ChimpDAO

/// « Unlock this card » : une holder dont le PIN est bloqué retape son code de déblocage, choisit un nouveau PIN et tape
/// la carte. UNLOCK PIN efface le PIN (bibliothèque Infineon, `examples/modify-pin/README.md`) : la carte doit finir avec
/// le nouveau, dans la même session. Le parcours tourne sur une carte simulée qui garde son état.
struct UnlockCardTests {
    private static let puk = Data([0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8])
    private let key = MockChipReader.secp256k1Key
    private var card: PINCard { PINCard(key: key, name: "Jungle", color: .jungle, number: "0007") }

    private func model(over chip: FakeInfineon) -> UnlockCardModel {
        UnlockCardModel(card: card, unlocking: TransportUnlocking(chip: chip))
    }

    /// Revue → code → nouveau PIN deux fois ; le scan automatique est remplacé par un `scan()` direct.
    private func typed(_ model: UnlockCardModel, code: String, pin: String = "5678") {
        model.continueFromReview()
        model.pukEntry = code
        model.submitCode()
        model.pinCompleted(pin)
        model.pinCompleted(pin)
    }

    @Test("Code faux : essais restants, aucun second tap ; code juste : la carte finit avec le nouveau PIN et un nouveau code")
    func wrongThenRightCode() async throws {
        let chip = FakeInfineon(key: key, pinBlocked: true, puk: Self.puk)
        let model = model(over: chip)

        model.continueFromReview()
        model.pukEntry = "pas un code"
        model.submitCode()
        #expect(model.screen == .code)
        #expect(model.codeProblem == .badFormat)
        #expect(chip.unlockFrames == 0, "Un code mal formé ne touche jamais la carte")

        typed(model, code: "ffff ffff ffff ffff")
        #expect(model.isShowingTapSheet)
        await model.scan()
        #expect(model.screen == .code)
        #expect(model.codeProblem == .wrong(triesLeft: 2))
        #expect(model.pukEntry.isEmpty)
        try await Task.sleep(for: .milliseconds(600))
        #expect(chip.unlockFrames == 1, "Un code faux n'est jamais renvoyé tout seul")
        #expect(chip.pinBlocked && chip.pin == "1234")

        typed(model, code: "a1a2 a3a4 a5a6 a7a8")
        await model.scan()
        #expect(model.screen == .unlockCode)
        #expect(model.unlockCode == FakeInfineon.issuedPUK)
        #expect(chip.unlockFrames == 2)
        #expect(!chip.pinBlocked && chip.pinActive && chip.pin == "5678", "Le PIN effacé par le déblocage est remplacé dans la même session")
        model.acknowledgeUnlockCode()
        #expect(model.unlockCode == nil)
        #expect(model.screen == .done(codeLost: false))
    }

    @Test("Réponse perdue : on vérifie la carte sans renvoyer le code ; déblocage fait ou non, la carte ne reste pas sans PIN")
    func lostResponse() async throws {
        // Le code est arrivé, la carte l'a accepté, mais sa réponse s'est perdue : plus de PIN sur la carte.
        let applied = FakeInfineon(key: key, pinBlocked: true, puk: Self.puk, drop: .unlock(applied: true))
        let appliedModel = model(over: applied)
        typed(appliedModel, code: "a1a2a3a4a5a6a7a8")
        await appliedModel.scan()
        #expect(appliedModel.screen == .unknownOutcome)
        try await Task.sleep(for: .milliseconds(600))
        #expect(applied.unlockFrames == 1, "Pas de second UNLOCK tout seul")
        #expect(!applied.pinActive)
        await appliedModel.settle()
        #expect(applied.unlockFrames == 1, "La vérification n'envoie jamais le code")
        #expect(applied.pin == "5678")
        #expect(appliedModel.screen == .unlockCode)

        // Le code n'est jamais arrivé : la carte est toujours bloquée, on revient au code.
        let lost = FakeInfineon(key: key, pinBlocked: true, puk: Self.puk, drop: .unlock(applied: false))
        let lostModel = model(over: lost)
        typed(lostModel, code: "a1a2a3a4a5a6a7a8")
        await lostModel.scan()
        await lostModel.settle()
        #expect(lost.unlockFrames == 1)
        #expect(lost.pinBlocked && lost.pin == "1234")
        #expect(lostModel.screen == .code)
        #expect(lostModel.codeProblem == .notUnlocked)
    }

    @Test("Plus aucun essai : message final, plus de saisie")
    func lockedForGood() async {
        let chip = FakeInfineon(key: key, pinBlocked: true, puk: Self.puk, pukTries: 0)
        let model = model(over: chip)
        typed(model, code: "a1a2a3a4a5a6a7a8")
        await model.scan()
        #expect(model.screen == .lockedForGood)
        #expect(!model.back())
    }
}

private struct TransportUnlocking: CardUnlocking {
    let chip: FakeInfineon

    func unlock(expectedKey: ChipPublicKey, puk: Data, newPIN: String) async throws -> Data {
        try await ChipSigning.unlockAndSetPIN(chip, expectedKey: expectedKey, puk: puk, newPIN: newPIN)
    }

    func settle(expectedKey: ChipPublicKey, newPIN: String) async throws -> Data? {
        try await ChipSigning.settlePIN(chip, expectedKey: expectedKey, newPIN: newPIN)
    }
}
