import Foundation
import Testing
@testable import ChimpDAO

/// Débloquer une Infineon avec son PUK. ⚠️ UNLOCK PIN n'est pas dans le bridge : APDU et statuts relevés dans la
/// bibliothèque officielle d'Infineon `BlockchainSecurity2Go-Python-Library` (`blocksec2go/commands.py`,
/// `unlock_pin`, et `blocksec2go/cli/unlock_pin.py`), source autorisée par Pamphile le 2026-12-09.
struct UnlockPINTests {
    private let key = Fixture.infineonKey
    private static let puk = FakeInfineon.issuedPUK

    // MARK: Octets et statuts (bibliothèque Infineon)

    @Test("UNLOCK PIN : 00 46 00 00 08 <8 octets de PUK> 00 ; PUK de mauvaise taille refusé avant le tap ; 90 00, 63 Cx, 69 83, 69 85, autre")
    func wire() throws {
        #expect(try Infineon2Go.unlockPINAPDU(puk: Self.puk).hexString == "00460000080123456789abcdef00")
        for size in [0, 7, 9] {
            #expect(throws: ChipError.invalidPUK) { try Infineon2Go.unlockPINAPDU(puk: Data(count: size)) }
        }

        try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x90, sw2: 0x00))
        #expect(throws: ChipError.wrongPUK(retriesLeft: 2)) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x63, sw2: 0xC2)) }
        #expect(throws: ChipError.wrongPUK(retriesLeft: 0)) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x63, sw2: 0xC0)) }
        #expect(throws: ChipError.pinNotSet) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x85)) }
        #expect(throws: ChipError.status(command: "UNLOCK PIN", statusWord: 0x6A80)) {
            try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x6A, sw2: 0x80))
        }
        // `69 83` : à VERIFY PIN et CHANGE PIN c'est « le PIN est bloqué, prends le PUK », à UNLOCK PIN c'est « c'est
        // fini ». Les confondre enverrait quelqu'un chercher un code qui ne marchera plus.
        #expect(throws: ChipError.cardLockedForGood) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x83)) }
        #expect(throws: ChipError.pinLocked) { try Infineon2Go.parseChangePIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x83)) }
    }

    /// Le tour complet du format, qui est **le** piège de cette commande : la carte rend 8 octets, on les affiche en
    /// hexadécimal, la personne les recopie, et ce qui repart doit être les mêmes 8 octets, pas leurs 16 caractères.
    @Test("Le PUK retapé : 16 caractères hexadécimaux, séparateurs et casse libres, le reste refusé ; aller-retour des octets rendus par SET PIN")
    func typedPUK() throws {
        for typed in ["0123456789abcdef", "0123456789ABCDEF", "0123 4567 89ab cdef", "01-23-45-67-89-ab-cd-ef", " 01:23:45:67:89:AB:CD:EF "] {
            #expect(try Infineon2Go.puk(typed: typed) == Self.puk, "\(typed)")
        }
        for typed in ["0123456789abcde", "0123456789abcdef00", "", "0123456789abcdeg", "pas un code du tout"] {
            #expect(throws: ChipError.invalidPUK, "\(typed)") { try Infineon2Go.puk(typed: typed) }
        }

        let fromCard = try Infineon2Go.parseSetPIN(APDUResponse(data: Self.puk, sw1: 0x90, sw2: 0x00))
        let shown = fromCard.hexString
        #expect(shown.count == 16)
        let retyped = try Infineon2Go.puk(typed: shown)
        #expect(retyped == fromCard)
        #expect(try Infineon2Go.unlockPINAPDU(puk: retyped).suffix(9).prefix(8) == fromCard)
    }

    // MARK: La carte qui garde son état

    @Test("Débloquer une Infineon bloquée : mauvais PUK (essais restants), puis le bon ; sans PIN ou PUK de mauvaise taille la carte n'est pas touchée ; réponse perdue = issue inconnue")
    func unlockStory() async throws {
        let card = FakeInfineon(key: key, pinBlocked: true)
        await #expect(throws: ChipError.wrongPUK(retriesLeft: 2)) {
            try await ChipSigning.unlockPIN(card, expectedKey: self.key, puk: Data(repeating: 0xEE, count: 8))
        }
        #expect(card.pinBlocked)

        let before = card.sent.count
        try await ChipSigning.unlockPIN(card, expectedKey: key, puk: Self.puk)
        #expect(card.sent.dropFirst(before).map { $0.prefix(2).hexString } == ["00a4", "00a4", "0016", "00a4", "0046"])
        #expect(card.sent.last?.hexString == "00460000080123456789abcdef00")
        #expect(!card.pinBlocked && !card.pinActive, "UNLOCK PIN efface le PIN : la carte n'en a plus jusqu'à ce qu'on lui en donne un")

        // Une carte sans PIN ne reçoit aucun PUK ; un PUK de mauvaise taille n'ouvre même pas la carte.
        let noPIN = FakeInfineon(key: key, pin: nil)
        await #expect(throws: ChipError.pinNotSet) { try await ChipSigning.unlockPIN(noPIN, expectedKey: self.key, puk: Self.puk) }
        #expect(!noPIN.sent.contains { $0.prefix(2) == Data([0x00, 0x46]) })
        let untouched = FakeInfineon(key: key, pinBlocked: true)
        await #expect(throws: ChipError.invalidPUK) { try await ChipSigning.unlockPIN(untouched, expectedKey: self.key, puk: Data(count: 4)) }
        #expect(untouched.sent.isEmpty, "Rien n'a été envoyé : pas même le SELECT de détection")

        // Carte retirée pendant UNLOCK PIN : issue inconnue ; avant : erreur normale.
        let during = FakeInfineon(key: key, pinBlocked: true, drop: .unlock(applied: false))
        await #expect(throws: UnlockPINOutcomeUnknown(underlying: .transport("Tag connection lost"))) {
            try await ChipSigning.unlockPIN(during, expectedKey: self.key, puk: Self.puk)
        }
        let beforeCommand = FakeInfineon(key: key, pinBlocked: true, drop: .keyInfo)
        await #expect(throws: ChipError.transport("Tag connection lost")) {
            try await ChipSigning.unlockPIN(beforeCommand, expectedKey: self.key, puk: Self.puk)
        }
    }
}
