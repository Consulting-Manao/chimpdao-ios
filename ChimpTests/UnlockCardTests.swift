import Foundation
import Testing
@testable import ChimpDAO

/// « Unlock this card » : une holder dont le PIN est bloqué retape son code de déblocage, choisit un nouveau PIN et tape
/// la carte. UNLOCK PIN efface le PIN (bibliothèque Infineon, `examples/modify-pin/README.md`) : la carte doit finir avec
/// le nouveau, dans la même session. Le parcours tourne sur une carte simulée qui garde son état.
struct UnlockCardTests {
    private static let puk = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
    private let key = MockChipReader.secp256k1Key
    private var card: PINCard { PINCard(key: key, name: "Jungle", color: .jungle, number: "0007") }

    private func model(over chip: BlockedCard) -> UnlockCardModel {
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
        let chip = BlockedCard(key: key, puk: Self.puk)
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
        #expect(chip.blocked && chip.pin == "1234")

        typed(model, code: "0123 4567 89ab cdef")
        await model.scan()
        #expect(model.screen == .unlockCode)
        #expect(model.unlockCode == BlockedCard.newPUK)
        #expect(chip.unlockFrames == 2)
        #expect(!chip.blocked && chip.pinActive && chip.pin == "5678", "Le PIN effacé par le déblocage est remplacé dans la même session")
        model.acknowledgeUnlockCode()
        #expect(model.unlockCode == nil)
        #expect(model.screen == .done(codeLost: false))
    }

    @Test("Réponse perdue : on vérifie la carte sans renvoyer le code ; déblocage fait ou non, la carte ne reste pas sans PIN")
    func lostResponse() async throws {
        // Le code est arrivé, la carte l'a accepté, mais sa réponse s'est perdue : plus de PIN sur la carte.
        let applied = BlockedCard(key: key, puk: Self.puk, dropUnlockResponse: true, applyBeforeDrop: true)
        let appliedModel = model(over: applied)
        typed(appliedModel, code: "0123456789abcdef")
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
        let lost = BlockedCard(key: key, puk: Self.puk, dropUnlockResponse: true, applyBeforeDrop: false)
        let lostModel = model(over: lost)
        typed(lostModel, code: "0123456789abcdef")
        await lostModel.scan()
        await lostModel.settle()
        #expect(lost.unlockFrames == 1)
        #expect(lost.blocked && lost.pin == "1234")
        #expect(lostModel.screen == .code)
        #expect(lostModel.codeProblem == .notUnlocked)
    }

    @Test("Plus aucun essai : message final, plus de saisie")
    func lockedForGood() async {
        let chip = BlockedCard(key: key, puk: Self.puk, triesLeft: 0)
        let model = model(over: chip)
        typed(model, code: "0123456789abcdef")
        await model.scan()
        #expect(model.screen == .lockedForGood)
        #expect(!model.back())
    }
}

private struct TransportUnlocking: CardUnlocking {
    let chip: BlockedCard

    func unlock(expectedKey: ChipPublicKey, puk: Data, newPIN: String) async throws -> Data {
        try await ChipSigning.unlockAndSetPIN(chip, expectedKey: expectedKey, puk: puk, newPIN: newPIN)
    }

    func settle(expectedKey: ChipPublicKey, newPIN: String) async throws -> Data? {
        try await ChipSigning.settlePIN(chip, expectedKey: expectedKey, newPIN: newPIN)
    }
}

/// Infineon dont le PIN (1234) est bloqué : SELECT, GET KEY INFO, UNLOCK PIN (efface le PIN ; `63 Cx` si le code est faux),
/// SET PIN, VERIFY PIN. Garde son état et compte les trames UNLOCK PIN.
private final class BlockedCard: APDUTransport, @unchecked Sendable {
    static let newPUK = Data([0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8])
    private(set) var unlockFrames = 0
    private(set) var pin: String? = "1234"
    private(set) var blocked = true
    private var triesLeft: Int
    let key: ChipPublicKey
    let puk: Data
    let dropUnlockResponse: Bool
    let applyBeforeDrop: Bool

    var pinActive: Bool { pin != nil }

    init(key: ChipPublicKey, puk: Data, triesLeft: Int = 3, dropUnlockResponse: Bool = false, applyBeforeDrop: Bool = false) {
        self.key = key
        self.puk = puk
        self.triesLeft = triesLeft
        self.dropUnlockResponse = dropUnlockResponse
        self.applyBeforeDrop = applyBeforeDrop
    }

    func send(_ apdu: Data) async throws -> APDUResponse {
        let ok = { (data: Data) in APDUResponse(data: data, sw1: 0x90, sw2: 0x00) }
        let status = { (sw1: UInt8, sw2: UInt8) in APDUResponse(data: Data(), sw1: sw1, sw2: sw2) }
        if apdu == Infineon2Go.selectAPDU { return ok(Data([pinActive ? 0x01 : 0x00])) }
        switch apdu.prefix(2).hexString {
        case "0016":
            return ok(Data(count: 8) + key.bytes)
        case "0046":
            unlockFrames += 1
            guard triesLeft > 0 else { return status(0x69, 0x83) }
            guard apdu.subdata(in: 5..<13) == puk else {
                triesLeft -= 1
                return status(0x63, 0xC0 | UInt8(triesLeft))
            }
            if applyBeforeDrop || !dropUnlockResponse {
                pin = nil
                blocked = false
            }
            if dropUnlockResponse { throw ChipError.transport("Tag connection lost") }
            return ok(Data())
        case "0040":
            pin = String(decoding: apdu.subdata(in: 5..<(5 + Int(apdu[4]))), as: UTF8.self)
            return ok(Self.newPUK)
        case "0044":
            if blocked { return status(0x69, 0x83) }
            let typed = String(decoding: apdu.subdata(in: 5..<(5 + Int(apdu[4]))), as: UTF8.self)
            return typed == pin ? ok(Data()) : status(0x63, 0xC2)
        default:
            return status(0x6D, 0x00)
        }
    }
}
