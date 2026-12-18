import Foundation
import Testing
@testable import ChimpDAO

/// Changer le PIN d'une Infineon. ⚠️ CHANGE PIN n'est pas dans le bridge : APDU et statuts du manuel Infineon
/// « Blockchain Security 2Go Starter Kit », Edition 2019-03-10, §3.3 et §4.3.3.3 (journal du 2026-09-30).
struct ChangePINTests {
    private let key = Fixture.infineonKey
    private static let puk = FakeInfineon.issuedPUK

    // MARK: Octets et statuts (manuel Infineon)

    @Test("CHANGE PIN 1234 → 5678 : 00 42 00 00 0A 04 31 32 33 34 04 35 36 37 38 08 ; réponse : 8 octets de PUK, 63 Cx / 69 83 / 69 85 / autre")
    func wire() throws {
        #expect(try Infineon2Go.changePINAPDU(current: "1234", new: "5678").hexString == "004200000a0431323334043536373808")
        #expect(throws: ChipError.invalidPINLength) { try Infineon2Go.changePINAPDU(current: "123", new: "5678") }
        #expect(throws: ChipError.invalidPINLength) { try Infineon2Go.changePINAPDU(current: "1234", new: String(repeating: "1", count: 63)) }

        #expect(try Infineon2Go.parseChangePIN(APDUResponse(data: Self.puk, sw1: 0x90, sw2: 0x00)) == Self.puk)
        #expect(throws: ChipError.wrongPIN(retriesLeft: 2)) { try Infineon2Go.parseChangePIN(APDUResponse(data: Data(), sw1: 0x63, sw2: 0xC2)) }
        #expect(throws: ChipError.pinLocked) { try Infineon2Go.parseChangePIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x83)) }
        #expect(throws: ChipError.pinNotSet) { try Infineon2Go.parseChangePIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x85)) }
        #expect(throws: ChipError.status(command: "CHANGE PIN", statusWord: 0x6A80)) {
            try Infineon2Go.parseChangePIN(APDUResponse(data: Data(), sw1: 0x6A, sw2: 0x80))
        }
        #expect(throws: ChipError.self) { try Infineon2Go.parseChangePIN(APDUResponse(data: Data([1, 2, 3]), sw1: 0x90, sw2: 0x00)) }
    }

    // MARK: La carte qui garde son état

    @Test("Changer le PIN : PIN actuel faux sans effet, puis le bon ; la carte finit avec le nouveau et un nouveau PUK ; sans PIN elle reçoit le nouveau par SET PIN ; réponse perdue = issue inconnue")
    func changeStory() async throws {
        let card = FakeInfineon(key: key)
        await #expect(throws: ChipError.wrongPIN(retriesLeft: 2)) {
            try await ChipSigning.changePIN(card, expectedKey: self.key, currentPIN: "0000", newPIN: "5678")
        }
        #expect(card.pin == "1234", "Un PIN actuel faux ne change rien")

        let before = card.sent.count
        let puk = try await ChipSigning.changePIN(card, expectedKey: key, currentPIN: "1234", newPIN: "5678")
        #expect(puk == Self.puk)
        #expect(card.sent.dropFirst(before).map { $0.prefix(2).hexString } == ["00a4", "00a4", "0016", "00a4", "0042"])
        #expect(card.sent.last?.hexString == "004200000a0431323334043536373808")
        #expect(card.pin == "5678")
        await #expect(throws: ChipError.wrongPIN(retriesLeft: 2)) { try await ChipSigning.verifyPIN(card, expectedKey: self.key, pin: "1234") }
        try await ChipSigning.verifyPIN(card, expectedKey: key, pin: "5678")

        // Carte sans PIN (déblocage interrompu) : elle reçoit le nouveau par SET PIN, le PIN actuel tapé n'existe pas.
        let noPIN = FakeInfineon(key: key, pin: nil)
        #expect(try await ChipSigning.changePIN(noPIN, expectedKey: key, currentPIN: "0000", newPIN: "5678") == Self.puk)
        #expect(!noPIN.sent.contains { $0.prefix(2) == Data([0x00, 0x42]) })
        #expect(noPIN.sent.last == (try Infineon2Go.setPINAPDU(pin: "5678")))
        #expect(noPIN.pin == "5678")

        // Carte retirée pendant CHANGE PIN : issue inconnue (jamais « rien n'a changé ») ; avant : erreur normale.
        let during = FakeInfineon(key: key, drop: .changePIN)
        await #expect(throws: ChangePINOutcomeUnknown(underlying: .transport("Tag connection lost"))) {
            try await ChipSigning.changePIN(during, expectedKey: self.key, currentPIN: "1234", newPIN: "5678")
        }
        let beforeCommand = FakeInfineon(key: key, drop: .keyInfo)
        await #expect(throws: ChipError.transport("Tag connection lost")) {
            try await ChipSigning.changePIN(beforeCommand, expectedKey: self.key, currentPIN: "1234", newPIN: "5678")
        }
    }

    // MARK: Parcours

    private var card: PINCard { PINCard(key: key, name: "Banana", color: .banana, number: "0007") }

    private func typed(_ model: ChangePINModel, current: String = "1234", new: String = "5678", confirm: String? = nil) {
        model.continueFromReview()
        model.pinCompleted(current)
        model.pinCompleted(new)
        model.pinCompleted(confirm ?? new)
    }

    @Test("Revue, PIN actuel, nouveau PIN deux fois, tap tout seul, nouveau code, fin ; les PIN vont à la carte, rien n'est gardé")
    func happyPath() async {
        let signer = PINSigner(result: .success(Self.puk))
        let model = ChangePINModel(card: card, signer: signer)
        #expect(model.screen == .review)
        #expect(!model.back(), "Retour depuis la revue : on quitte")
        typed(model)
        #expect(model.isShowingTapSheet, "Nouveau PIN confirmé : la feuille du tap s'ouvre, sans écran de plus")
        await eventually("le scan démarre tout seul") { model.screen == .unlockCode }
        #expect(signer.changes.count == 1, "Le scan a démarré tout seul, une seule fois")
        #expect(signer.changes.first?.current == "1234")
        #expect(signer.changes.first?.new == "5678")
        #expect(model.unlockCode == Self.puk)
        #expect(!model.isShowingTapSheet)
        model.acknowledgeUnlockCode()
        #expect(model.unlockCode == nil)
        #expect(model.screen == .done(codeLost: false))
    }

    @Test("Se tromper : confirmation différente, PIN actuel faux (essais restants), PIN bloqué (cadenas), autre carte tapée (feuille ouverte, rien de renvoyé)")
    func mistakes() async {
        let mismatch = ChangePINModel(card: card, signer: PINSigner(result: .success(Self.puk)))
        typed(mismatch, confirm: "9999")
        #expect(mismatch.screen == .new)
        #expect(mismatch.pinState == .mismatch)

        let wrong = ChangePINModel(card: card, signer: PINSigner(result: .failure(ChipError.wrongPIN(retriesLeft: 2))))
        typed(wrong)
        await wrong.scan()
        #expect(wrong.screen == .current)
        #expect(wrong.pinState == .wrong(triesLeft: 2))

        let locked = ChangePINModel(card: card, signer: PINSigner(result: .failure(ChipError.pinLocked)))
        typed(locked)
        await locked.scan()
        #expect(locked.pinState == .blocked)

        let signer = PINSigner(result: .failure(ChipError.wrongCard))
        let other = ChangePINModel(card: card, signer: signer)
        typed(other)
        await other.scan()
        #expect(other.problem?.kind == .otherCard)
        #expect(other.screen == .confirmNew)
        #expect(other.isShowingTapSheet)
        #expect(signer.changes.count == 1, "« Scan my card » a été tapé avant la pause : pas de second scan")
    }

    @Test("Réponse perdue : « Did it work? » ; le nouveau PIN marche → fait, code perdu ; il ne marche pas → l'ancien est le bon")
    func unknownOutcome() async {
        let newWorks = PINSigner(result: .failure(ChangePINOutcomeUnknown(underlying: .transport("lost"))), verify: nil)
        let model = ChangePINModel(card: card, signer: newWorks)
        typed(model)
        await model.scan()
        #expect(model.screen == .unknownOutcome)
        await model.checkNewPIN()
        #expect(newWorks.verified == ["5678"], "La vérification se fait avec le nouveau PIN")
        #expect(model.screen == .done(codeLost: true))

        let oldWorks = PINSigner(result: .failure(ChangePINOutcomeUnknown(underlying: .transport("lost"))), verify: .wrongPIN(retriesLeft: 2))
        let other = ChangePINModel(card: card, signer: oldWorks)
        typed(other)
        await other.scan()
        await other.checkNewPIN()
        #expect(other.screen == .current)
        #expect(other.recoveryResult == .oldPINStillActive(triesLeft: 2))

        // Carte sans PIN (déblocage interrompu) dont le premier PIN s'est perdu : elle n'en a toujours pas, on recommence.
        let stillNone = PINSigner(result: .failure(ChangePINOutcomeUnknown(underlying: .transport("lost"))), verify: .pinNotSet)
        let fresh = ChangePINModel(card: card, signer: stillNone)
        typed(fresh)
        await fresh.scan()
        await fresh.checkNewPIN()
        #expect(fresh.screen == .current)
        #expect(fresh.recoveryResult == .stillNoPIN)
    }

    /// Revue de sécurité F-0e56f87ab8 : la session NFC remplaçait ces erreurs par l'annulation d'iOS, et le parcours
    /// renvoyait le PIN ou le PUK. Aucun test ne ferme une vraie feuille NFC : la règle se vérifie sur la session.
    @Test("iOS ferme la feuille pendant un CHANGE PIN, un UNLOCK PIN ou un SET PIN resté sans réponse : l'issue reste inconnue (le PUK gardé), jamais une simple annulation")
    func closedSheetKeepsTheUnknownOutcome() {
        let lost = ChipError.transport("lost")
        #expect(NFCTagSession.cause(of: ChangePINOutcomeUnknown(underlying: lost), invalidation: .cancelled) as? ChangePINOutcomeUnknown
            == ChangePINOutcomeUnknown(underlying: .cancelled))
        #expect(NFCTagSession.cause(of: UnlockPINOutcomeUnknown(underlying: lost), invalidation: .timeout) as? UnlockPINOutcomeUnknown
            == UnlockPINOutcomeUnknown(underlying: .timeout))
        #expect(NFCTagSession.cause(of: PINSetButSigningFailed(puk: Self.puk, underlying: lost), invalidation: .cancelled) as? PINSetButSigningFailed
            == PINSetButSigningFailed(puk: Self.puk, underlying: .cancelled))
        #expect(NFCTagSession.cause(of: lost, invalidation: .cancelled) as? ChipError == .cancelled, "Ailleurs, la cause d'iOS reste la vraie")
    }
}

/// Faux signataire pour le parcours : résultat de CHANGE PIN et de VERIFY PIN réglables ; garde les PIN reçus.
private final class PINSigner: ChipSigner {
    let result: Result<Data, Error>
    let verify: ChipError?
    private(set) var changes: [(current: String, new: String)] = []
    private(set) var verified: [String] = []

    init(result: Result<Data, Error>, verify: ChipError? = nil) {
        self.result = result
        self.verify = verify
    }

    func sign(digests: [Data], expectedKey: ChipPublicKey, pin: String?) async throws -> [ChipSignedDigest] { throw ChipError.pinUnsupported }
    func sign(digests: [Data], acceptedKeys: [ChipPublicKey], pin: String?) async throws -> CardSignatures { throw ChipError.pinUnsupported }
    func readOrSign(digests: [Data], acceptedKeys: [ChipPublicKey]) async throws -> ReadOrSign { throw ChipError.pinUnsupported }
    func setPINAndSign(digests: [Data], expectedKey: ChipPublicKey, newPIN: String) async throws -> PINSetupSignatures { throw ChipError.pinUnsupported }

    func verifyPIN(expectedKey: ChipPublicKey, pin: String) async throws {
        verified.append(pin)
        if let verify { throw verify }
    }

    func changePIN(expectedKey: ChipPublicKey, currentPIN: String, newPIN: String) async throws -> Data {
        changes.append((currentPIN, newPIN))
        return try result.get()
    }
}
