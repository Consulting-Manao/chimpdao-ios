import Foundation
import Testing
@testable import ChimpDAO

/// Signature par la puce : APDU (comparés à `nfc-bridge/server/chips/infineon2go.js` et `duox.js`),
/// décodage DER et low-S (valeurs calculées par `der.js` et `normalizeSignature` du terminal).
/// Les cartes sont des `FakeInfineon` qui gardent leur état (PIN vérifié par session, essais).
struct ChipSigningTests {
    private let key = Fixture.infineonKey
    private let digest = Data((0..<32).map { UInt8($0) })

    // MARK: DER et low-S

    @Test("DER → r ‖ s low-S : vecteurs de der.js et du terminal, bornes n/2 des deux courbes, DER mal formée refusée")
    func derAndLowS() throws {
        let nMinus1K1 = "fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364140"
        let nMinus5R1 = "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc63254c"
        // (courbe, r ‖ s reçu, r ‖ s low-S attendu)
        let normalized: [(ChipCurve, String, String)] = [
            (.secp256k1, String(repeating: "11", count: 32) + nMinus1K1, String(repeating: "11", count: 32) + String(repeating: "00", count: 31) + "01"),
            (.p256, String(repeating: "22", count: 32) + nMinus5R1, String(repeating: "22", count: 32) + String(repeating: "00", count: 31) + "05"),
        ]
        for (curve, high, low) in normalized {
            #expect(try SignatureEncoding.lowS(Data(hex: high)!, curve: curve).hexString == low)
        }

        // DER : 00 de tête retiré, s court complété à 32 octets, s haut normalisé (toRS de der.js).
        let r = String(repeating: "f1", count: 32)
        let der1 = Data(hex: "3045022100\(r)0220fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd036413e")!
        let der2 = Data(hex: "3044022100\(r)021f" + String(repeating: "7f", count: 31))!
        #expect(try SignatureEncoding.lowS(SignatureEncoding.rawSignature(fromDER: der1), curve: .secp256k1).hexString
            == r + String(repeating: "00", count: 31) + "03")
        #expect(try SignatureEncoding.lowS(SignatureEncoding.rawSignature(fromDER: der2), curve: .secp256k1).hexString
            == r + "00" + String(repeating: "7f", count: 31))

        for curve in [ChipCurve.secp256k1, .p256] {
            let r = Data(repeating: 0x33, count: 32)
            let half = Data(SignatureEncoding.halfOrder(of: curve))
            #expect(try SignatureEncoding.lowS(r + half, curve: curve) == r + half, "s = n/2 reste tel quel")
            let one = Data(repeating: 0, count: 31) + [1]
            #expect(try SignatureEncoding.lowS(r + one, curve: curve) == r + one)
            var halfPlusOne = [UInt8](half)
            halfPlusOne[31] += 1
            // n − (n/2 + 1) = n/2 (n est impair).
            #expect(try SignatureEncoding.lowS(r + halfPlusOne, curve: curve).suffix(32) == half)
        }

        for bad in ["", "3045", "31440220", "3006020101020201", "30450221" + String(repeating: "00", count: 10)] {
            #expect(throws: ChipError.self) { try SignatureEncoding.rawSignature(fromDER: Data(hex: bad) ?? Data()) }
        }
    }

    // MARK: Infineon : octets et statuts

    @Test("Infineon : VERIFY PIN, SIGN (octets du bridge), statuts 63Cx / 6983 / 6985, réponse à SIGN en r ‖ s low-S")
    func infineonSigningWire() throws {
        #expect(try Infineon2Go.verifyPINAPDU(pin: "1234").hexString == "004400000431323334")
        #expect(throws: ChipError.invalidPINLength) { try Infineon2Go.verifyPINAPDU(pin: "123") }
        #expect(throws: ChipError.invalidPINLength) { try Infineon2Go.verifyPINAPDU(pin: String(repeating: "1", count: 63)) }
        #expect(Infineon2Go.signAPDU(digest: digest).hexString == "0018010020" + digest.hexString + "00")

        #expect(throws: ChipError.wrongPIN(retriesLeft: 2)) { try Infineon2Go.checkVerifyPIN(APDUResponse(data: Data(), sw1: 0x63, sw2: 0xC2)) }
        #expect(throws: ChipError.pinLocked) { try Infineon2Go.checkVerifyPIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x83)) }
        #expect(throws: ChipError.pinRequired) { try Infineon2Go.parseSign(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x85)) }

        // DER à partir de l'octet 8, mise en r ‖ s low-S (s = n − 3 → 3).
        let der = Data(hex: "3045022100f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f10220fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd036413e")!
        let response = APDUResponse(data: Data([0, 0, 0, 9, 0, 0, 0, 4]) + der, sw1: 0x90, sw2: 0x00)
        #expect(try Infineon2Go.parseSign(response).hexString
            == "f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f10000000000000000000000000000000000000000000000000000000000000003")
    }

    @Test("DUOX : Internal Authenticate (octets du bridge) et sa réponse, TLV 81 10 RndB et 82 40 r ‖ s")
    func duoxSigningWire() throws {
        #expect(Duox.internalAuthenticateAPDU(challenge: digest.prefix(16)).hexString
            == "0088000116" + "8000" + "7c128110" + digest.prefix(16).hexString + "00")

        let rndB = Data(repeating: 0xAB, count: 16)
        let rs = Data(repeating: 0x22, count: 64)
        let response = APDUResponse(data: Data([0x7C, 0x54, 0x81, 0x10]) + rndB + [0x82, 0x40] + rs, sw1: 0x90, sw2: 0x00)
        let parsed = try Duox.parseInternalAuthenticate(response)
        #expect(parsed.rndB == rndB)
        #expect(parsed.signature == rs)
        #expect(throws: ChipError.self) { try Duox.parseInternalAuthenticate(APDUResponse(data: Data([0x81, 0x10]), sw1: 0x90, sw2: 0x00)) }
        #expect(throws: ChipError.status(command: "Internal Authenticate", statusWord: 0x6982)) {
            try Duox.parseInternalAuthenticate(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x82))
        }
    }

    // MARK: Infineon : la carte qui garde son état

    @Test("Signer avec une Infineon : PIN faux puis juste, deux digests en un tap, carte bloquée, sans PIN ; une carte à PIN ne signe jamais sans")
    func infineonSigningStory() async throws {
        let card = FakeInfineon(key: key)
        func signed(_ pin: String?, _ digests: [Data]? = nil) async throws -> [ChipSignedDigest] {
            try await ChipSigning.sign(card, digests: digests ?? [digest], expectedKey: key, pin: pin)
        }

        // Une liste vide ou un digest de mauvaise taille : refusés avant tout envoi.
        await #expect(throws: ChipError.self) { try await signed("1234", [digest, Data(count: 31)]) }
        await #expect(throws: ChipError.self) { try await signed("1234", []) }
        #expect(card.sent.isEmpty)

        // Un PIN faux : la carte le refuse, rien n'est signé ; le bon signe.
        await #expect(throws: ChipError.wrongPIN(retriesLeft: 2)) { try await signed("9999") }
        #expect(!card.sent.contains { $0.count > 1 && $0[1] == 0x18 })
        guard case .secp256k1(let signature) = try await signed("1234")[0] else { Issue.record("expected secp256k1"); return }
        #expect(signature.count == 64)
        #expect(card.sent.suffix(3).map(\.hexString) == [
            Infineon2Go.selectAPDU.hexString, "004400000431323334", "0018010020" + digest.hexString + "00",
        ])

        // Deux digests en un tap (possession + set_owner) : une lecture, puis SELECT → VERIFY PIN → SIGN pour chacun, dans l'ordre.
        let second = Data((0..<32).map { UInt8(255 - $0) })
        #expect(try await signed("1234", [digest, second]).count == 2)
        #expect(card.sent.suffix(6).map(\.hexString) == [
            Infineon2Go.selectAPDU.hexString, "004400000431323334", "0018010020" + digest.hexString + "00",
            Infineon2Go.selectAPDU.hexString, "004400000431323334", "0018010020" + second.hexString + "00",
        ])

        // Sans PIN, une carte qui en a un refuse SIGN (6985).
        await #expect(throws: ChipError.pinRequired) { try await signed(nil) }

        // PIN bloqué : le statut de la carte remonte, rien n'est signé.
        let blocked = FakeInfineon(key: key, pinBlocked: true)
        await #expect(throws: ChipError.pinLocked) {
            try await ChipSigning.sign(blocked, digests: [self.digest], expectedKey: self.key, pin: "1234")
        }
        #expect(!blocked.sent.contains { $0.count > 1 && $0[1] == 0x18 })

        // La radio coupe entre deux signatures : l'erreur remonte, la première erreur arrête tout.
        let dropping = FakeInfineon(key: key, drop: .sign(after: 1))
        await #expect(throws: ChipError.transport("Tag connection lost")) {
            try await ChipSigning.sign(dropping, digests: [self.digest, second], expectedKey: self.key, pin: "1234")
        }

        // Une Infineon sans PIN (déblocage interrompu) : seul l'onboarding la fait signer ; tout autre geste exige son PIN d'abord.
        let noPIN = FakeInfineon(key: key, pin: nil)
        await #expect(throws: ChipError.pinNotSet) {
            try await ChipSigning.sign(noPIN, digests: [self.digest], acceptedKeys: [self.key], pin: nil)
        }
        #expect(!noPIN.sent.contains { $0.count > 1 && $0[1] == 0x18 })
    }

    @Test("VERIFY PIN seul (reconnexion) : lecture de la clé puis SELECT → VERIFY PIN, jamais de SIGN ; PIN faux, bloqué, sans PIN ou trop court refusés")
    func verifyPINStory() async throws {
        let card = FakeInfineon(key: key)
        try await ChipSigning.verifyPIN(card, expectedKey: key, pin: "1234")
        #expect(card.sent.map(\.hexString) == [
            Infineon2Go.selectAPDU.hexString, Infineon2Go.selectAPDU.hexString, "0016010000",
            Infineon2Go.selectAPDU.hexString, "004400000431323334",
        ])

        await #expect(throws: ChipError.wrongPIN(retriesLeft: 2)) { try await ChipSigning.verifyPIN(card, expectedKey: self.key, pin: "9999") }
        let blocked = FakeInfineon(key: key, pinBlocked: true)
        await #expect(throws: ChipError.pinLocked) { try await ChipSigning.verifyPIN(blocked, expectedKey: self.key, pin: "1234") }

        let noPIN = FakeInfineon(key: key, pin: nil)
        await #expect(throws: ChipError.pinNotSet) { try await ChipSigning.verifyPIN(noPIN, expectedKey: self.key, pin: "1234") }
        let short = FakeInfineon(key: key)
        await #expect(throws: ChipError.invalidPINLength) { try await ChipSigning.verifyPIN(short, expectedKey: self.key, pin: "123") }

        for touched in [card, blocked, noPIN, short] {
            #expect(!touched.sent.contains { $0.count > 1 && $0[1] == 0x18 }, "Rien n'est signé")
        }
        #expect(!noPIN.sent.contains { $0.count > 1 && $0[1] == 0x44 }, "Une carte sans PIN ne reçoit pas de VERIFY")
        #expect(short.sent.isEmpty, "Un PIN trop court n'ouvre même pas la carte")
    }

    // MARK: La garde de la mauvaise carte

    @Test("Autre carte que celle attendue : chaque geste refuse et la carte ne reçoit ni SET PIN, CHANGE PIN, VERIFY, UNLOCK ni SIGN")
    func wrongCardIsRefusedEverywhere() async {
        let expected = key
        let digests = [digest]
        let gestures: [(name: String, error: ChipError, run: (FakeInfineon) async throws -> Void)] = [
            ("sign", .wrongCard, { _ = try await ChipSigning.sign($0, digests: digests, expectedKey: expected, pin: "1234") }),
            ("sign, plusieurs cartes acceptées", .cardNotAccepted(tapped: Fixture.duoxKey),
             { _ = try await ChipSigning.sign($0, digests: digests, acceptedKeys: [expected], pin: "1234") }),
            ("readOrSign", .cardNotAccepted(tapped: Fixture.duoxKey),
             { _ = try await ChipSigning.readOrSign($0, digests: digests, acceptedKeys: [expected]) }),
            ("setPINAndSign", .wrongCard, { _ = try await ChipSigning.setPINAndSign($0, digests: digests, expectedKey: expected, newPIN: "1234") }),
            ("verifyPIN", .wrongCard, { try await ChipSigning.verifyPIN($0, expectedKey: expected, pin: "1234") }),
            ("changePIN", .wrongCard, { _ = try await ChipSigning.changePIN($0, expectedKey: expected, currentPIN: "1234", newPIN: "5678") }),
            ("unlockPIN", .wrongCard, { try await ChipSigning.unlockPIN($0, expectedKey: expected, puk: FakeInfineon.issuedPUK) }),
            ("unlockAndSetPIN", .wrongCard,
             { _ = try await ChipSigning.unlockAndSetPIN($0, expectedKey: expected, puk: FakeInfineon.issuedPUK, newPIN: "5678") }),
            ("settlePIN", .wrongCard, { _ = try await ChipSigning.settlePIN($0, expectedKey: expected, newPIN: "5678") }),
        ]
        let forbidden: Set<UInt8> = [0x40, 0x42, 0x44, 0x46, 0x18]
        for gesture in gestures {
            let card = FakeInfineon(key: Fixture.duoxKey)
            await #expect(throws: gesture.error, "\(gesture.name)") { try await gesture.run(card) }
            #expect(card.sent.contains { $0.count > 1 && $0[1] == 0x16 }, "\(gesture.name) : la carte a été lue")
            #expect(!card.sent.contains { $0.count > 1 && forbidden.contains($0[1]) }, "\(gesture.name) : rien n'est envoyé à la mauvaise carte")
        }
    }
}
