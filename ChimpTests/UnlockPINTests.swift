import Foundation
import Testing
@testable import ChimpDAO

/// Débloquer une Infineon avec son PUK. ⚠️ UNLOCK PIN n'est pas dans `reference/` : APDU et statuts relevés dans la
/// bibliothèque officielle d'Infineon `BlockchainSecurity2Go-Python-Library` (`blocksec2go/commands.py`,
/// `unlock_pin`, et `blocksec2go/cli/unlock_pin.py`), source autorisée par Pamphile le 2026-12-09.
struct UnlockPINTests {
    private let key = MockChipReader.secp256k1Key
    /// Le PUK des tests de SET PIN et CHANGE PIN, pour que les trois racontent la même carte.
    private static let puk = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])

    // MARK: APDU (bibliothèque Infineon)

    @Test("UNLOCK PIN : 00 46 00 00 08 <8 octets de PUK> 00, le PUK en octets bruts")
    func apdu() throws {
        #expect(try Infineon2Go.unlockPINAPDU(puk: Self.puk).hexString == "00460000080123456789abcdef00")
    }

    @Test("Un PUK qui ne fait pas 8 octets est refusé avant le tap : aucun essai consommé")
    func lengthIsCheckedBeforeTapping() {
        #expect(throws: ChipError.invalidPUK) { try Infineon2Go.unlockPINAPDU(puk: Data(count: 7)) }
        #expect(throws: ChipError.invalidPUK) { try Infineon2Go.unlockPINAPDU(puk: Data(count: 9)) }
        #expect(throws: ChipError.invalidPUK) { try Infineon2Go.unlockPINAPDU(puk: Data()) }
    }

    @Test("Réponse : 90 00 débloqué (sans données) ; 63 Cx mauvais PUK ; 69 83 bloquée pour de bon ; 69 85 pas de PIN")
    func response() throws {
        try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x90, sw2: 0x00))
        #expect(throws: ChipError.wrongPUK(retriesLeft: 2)) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x63, sw2: 0xC2)) }
        #expect(throws: ChipError.wrongPUK(retriesLeft: 0)) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x63, sw2: 0xC0)) }
        #expect(throws: ChipError.cardLockedForGood) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x83)) }
        #expect(throws: ChipError.pinNotSet) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x85)) }
        #expect(throws: ChipError.status(command: "UNLOCK PIN", statusWord: 0x6A80)) {
            try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x6A, sw2: 0x80))
        }
    }

    /// `69 83` ne veut pas dire la même chose selon la commande : à VERIFY PIN c'est « le PIN est bloqué, prends le
    /// PUK », à UNLOCK PIN c'est « c'est fini ». Les confondre, ce serait envoyer quelqu'un chercher un code qui ne
    /// marchera plus.
    @Test("Le même 69 83 : PIN bloqué à VERIFY PIN, carte perdue à UNLOCK PIN")
    func theSameStatusWordMeansTwoThings() {
        #expect(throws: ChipError.pinLocked) { try Infineon2Go.parseChangePIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x83)) }
        #expect(throws: ChipError.cardLockedForGood) { try Infineon2Go.parseUnlockPIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x83)) }
    }

    // MARK: Le PUK retapé

    @Test("16 caractères hexadécimaux, séparateurs et casse libres")
    func typedPUK() throws {
        #expect(try Infineon2Go.puk(typed: "0123456789abcdef") == Self.puk)
        #expect(try Infineon2Go.puk(typed: "0123456789ABCDEF") == Self.puk)
        #expect(try Infineon2Go.puk(typed: "0123 4567 89ab cdef") == Self.puk)
        #expect(try Infineon2Go.puk(typed: "01-23-45-67-89-ab-cd-ef") == Self.puk)
        #expect(try Infineon2Go.puk(typed: " 01:23:45:67:89:AB:CD:EF ") == Self.puk)
    }

    @Test("Trop court, trop long, ou pas de l'hexadécimal : refusé sans toucher à la carte")
    func typedPUKRefused() {
        #expect(throws: ChipError.invalidPUK) { try Infineon2Go.puk(typed: "0123456789abcde") }
        #expect(throws: ChipError.invalidPUK) { try Infineon2Go.puk(typed: "0123456789abcdef00") }
        #expect(throws: ChipError.invalidPUK) { try Infineon2Go.puk(typed: "") }
        #expect(throws: ChipError.invalidPUK) { try Infineon2Go.puk(typed: "0123456789abcdeg") }
        #expect(throws: ChipError.invalidPUK) { try Infineon2Go.puk(typed: "pas un code du tout") }
    }

    /// Le tour complet du format, qui est **le** piège de cette commande : la carte rend 8 octets, on les affiche en
    /// hexadécimal, la personne les recopie, et ce qui repart doit être les mêmes 8 octets — pas leurs 16 caractères.
    @Test("Aller-retour : les octets rendus par SET PIN, affichés, retapés, repartent identiques")
    func roundTrip() throws {
        let fromCard = try Infineon2Go.parseSetPIN(APDUResponse(data: Self.puk, sw1: 0x90, sw2: 0x00))
        let shown = fromCard.hexString
        #expect(shown.count == 16)
        let retyped = try Infineon2Go.puk(typed: shown)
        #expect(retyped == fromCard)
        #expect(try Infineon2Go.unlockPINAPDU(puk: retyped).suffix(9).prefix(8) == fromCard)
    }

    // MARK: Séquence sur la carte

    @Test("Séquence : détection (SELECT), SELECT, GET KEY INFO (bonne carte, PIN actif), SELECT, UNLOCK PIN")
    func sequence() async throws {
        let card = UnlockPINCard(key: key, pinActive: true, puk: Self.puk)
        try await ChipSigning.unlockPIN(card, expectedKey: key, puk: Self.puk)
        #expect(card.sent.map { $0.prefix(2).hexString } == ["00a4", "00a4", "0016", "00a4", "0046"])
        #expect(card.sent.last?.hexString == "00460000080123456789abcdef00")
    }

    @Test("Mauvais PUK : la carte dit combien d'essais restent")
    func wrongPUK() async {
        let card = UnlockPINCard(key: key, pinActive: true, puk: Self.puk)
        await #expect(throws: ChipError.wrongPUK(retriesLeft: 2)) {
            try await ChipSigning.unlockPIN(card, expectedKey: key, puk: Data(repeating: 0xEE, count: 8))
        }
    }

    @Test("Autre carte ou carte sans PIN : aucun PUK ne lui est envoyé")
    func refusedWithoutSendingPUK() async {
        let otherKey = try! ChipPublicKey(Data([0x04]) + Data(repeating: 7, count: 64))
        let other = UnlockPINCard(key: otherKey, pinActive: true, puk: Self.puk)
        await #expect(throws: ChipError.wrongCard) {
            try await ChipSigning.unlockPIN(other, expectedKey: key, puk: Self.puk)
        }
        #expect(!other.sent.contains { $0.prefix(2) == Data([0x00, 0x46]) })

        let noPIN = UnlockPINCard(key: key, pinActive: false, puk: Self.puk)
        await #expect(throws: ChipError.pinNotSet) {
            try await ChipSigning.unlockPIN(noPIN, expectedKey: key, puk: Self.puk)
        }
        #expect(!noPIN.sent.contains { $0.prefix(2) == Data([0x00, 0x46]) })
    }

    @Test("Un PUK de mauvaise taille : la carte n'est même pas lue")
    func badLengthNeverTaps() async {
        let card = UnlockPINCard(key: key, pinActive: true, puk: Self.puk)
        await #expect(throws: ChipError.invalidPUK) {
            try await ChipSigning.unlockPIN(card, expectedKey: key, puk: Data(count: 4))
        }
        #expect(card.sent.isEmpty, "Rien n'a été envoyé : pas même le SELECT de détection")
    }

    @Test("Carte retirée pendant UNLOCK PIN : issue inconnue ; avant : erreur normale")
    func lostResponse() async {
        let during = UnlockPINCard(key: key, pinActive: true, puk: Self.puk, dropOnUnlock: true)
        await #expect(throws: UnlockPINOutcomeUnknown(underlying: .transport("Tag connection lost"))) {
            try await ChipSigning.unlockPIN(during, expectedKey: key, puk: Self.puk)
        }
        let before = UnlockPINCard(key: key, pinActive: true, puk: Self.puk, dropOnKeyInfo: true)
        await #expect(throws: ChipError.transport("Tag connection lost")) {
            try await ChipSigning.unlockPIN(before, expectedKey: key, puk: Self.puk)
        }
    }
}

/// Infineon simulée pour UNLOCK PIN : SELECT (octet « PIN actif »), GET KEY INFO, UNLOCK PIN (`63 C2` si le PUK est
/// faux). Peut « perdre » la carte à GET KEY INFO ou pendant UNLOCK PIN. Garde toutes les commandes reçues.
private final class UnlockPINCard: APDUTransport, @unchecked Sendable {
    private(set) var sent: [Data] = []
    let key: ChipPublicKey
    let pinActive: Bool
    let puk: Data
    let dropOnUnlock: Bool
    let dropOnKeyInfo: Bool

    init(key: ChipPublicKey, pinActive: Bool, puk: Data, dropOnUnlock: Bool = false, dropOnKeyInfo: Bool = false) {
        self.key = key
        self.pinActive = pinActive
        self.puk = puk
        self.dropOnUnlock = dropOnUnlock
        self.dropOnKeyInfo = dropOnKeyInfo
    }

    func send(_ apdu: Data) async throws -> APDUResponse {
        sent.append(apdu)
        let ok = { (data: Data) in APDUResponse(data: data, sw1: 0x90, sw2: 0x00) }
        if apdu == Infineon2Go.selectAPDU { return ok(Data([pinActive ? 0x01 : 0x00])) }
        if apdu.prefix(2) == Data([0x00, 0x16]) {
            if dropOnKeyInfo { throw ChipError.transport("Tag connection lost") }
            return ok(Data(count: 8) + key.bytes)
        }
        if apdu.prefix(2) == Data([0x00, 0x46]) {
            if dropOnUnlock { throw ChipError.transport("Tag connection lost") }
            let length = Int(apdu[4])
            guard apdu.subdata(in: 5..<(5 + length)) == puk else { return APDUResponse(data: Data(), sw1: 0x63, sw2: 0xC2) }
            return ok(Data())
        }
        return APDUResponse(data: Data(), sw1: 0x6D, sw2: 0x00)
    }
}
