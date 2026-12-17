import Foundation
import Testing
@testable import ChimpDAO

// Mode admin (CHIMP_ADMIN) : absent de la Release, donc du schéma « Chimp Release Tests ».
#if CHIMP_ADMIN

// Code du mode admin : ces tests tournent avec l'action Test du schéma (configuration Debug, drapeau `CHIMP_ADMIN`).

/// Génération de la clé n°1 d'une Infineon vierge (mode admin, exception au slot 1 vide seulement).
/// Octets comparés à `infineon2go.js` du bridge (`generateKey`, `getPubkey`).
struct KeyGenerationTests {
    private let newKey = MockChipReader.secp256k1Key

    @Test("GENERATE KEY : octets du bridge (generateKey) ; réponse : octet 0 = index de la clé, statut refusé ou vide = erreur")
    func generateKeyWire() throws {
        #expect(Infineon2Go.generateKeyAPDU.hexString == "0002000000")
        #expect(try Infineon2Go.parseGenerateKey(APDUResponse(data: Data([0x01]), sw1: 0x90, sw2: 0x00)) == 1)
        #expect(throws: ChipError.status(command: "GENERATE KEY", statusWord: 0x6A84)) {
            try Infineon2Go.parseGenerateKey(APDUResponse(data: Data(), sw1: 0x6A, sw2: 0x84))
        }
        #expect(throws: ChipError.self) { try Infineon2Go.parseGenerateKey(APDUResponse(data: Data(), sw1: 0x90, sw2: 0x00)) }
    }

    /// Une carte vierge (slot 1 vide, sans PIN) que la génération remplit.
    private func blank(_ configure: (FakeInfineon) -> Void = { _ in }) -> FakeInfineon {
        let card = FakeInfineon(key: nil, pin: nil)
        card.newKey = newKey
        configure(card)
        return card
    }

    @Test("Préparer une carte : slot 1 vide → séquence exacte du bridge, clé créée puis relue ; une clé déjà là n'est jamais remplacée")
    func generationStory() async throws {
        let card = blank()
        #expect(try await ChipKeyGeneration.generateKey(card) == ChipKeyInfo(kind: .infineon2Go, publicKey: newKey, pinActive: false))
        #expect(card.sent.map(\.hexString) == [
            "00a404000dd276000004150200010000000100", // SELECT : détection
            "00a404000dd276000004150200010000000100", // SELECT
            "0016010000",                             // GET KEY INFO clé 1 → 6A88 attendu
            "00a404000dd276000004150200010000000100", // SELECT (withApp du bridge)
            "0002000000",                             // GENERATE KEY
            "00a404000dd276000004150200010000000100", // SELECT
            "0016010000",                             // GET KEY INFO sur l'index renvoyé (1)
        ])
        #expect(card.generateCount == 1)

        // La même carte, une seconde fois : sa clé est lue, jamais remplacée.
        await #expect(throws: ChipError.keyAlreadyPresent) { try await ChipKeyGeneration.generateKey(card) }
        #expect(try await ChipKeyGeneration.readOrGenerateKey(card).publicKey == newKey)
        #expect(card.generateCount == 1, "Jamais de GENERATE KEY sur une carte qui a une clé")

        // « Prepare a card », une seule session : slot vide → clé créée.
        let fresh = blank()
        #expect(try await ChipKeyGeneration.readOrGenerateKey(fresh) == ChipKeyInfo(kind: .infineon2Go, publicKey: newKey, pinActive: false))
        #expect(fresh.generateCount == 1)
    }

    @Test("Préparer une carte : tout ce que la puce répond d'autre est refusé, et une carte qui n'est pas vide n'est jamais générée")
    func generationRefusals() async {
        // Autres statuts « pas de clé » du bridge (6A82, 6985) : refus, aucun GENERATE KEY.
        for sw: UInt16 in [0x6A82, 0x6985] {
            let card = blank { $0.emptySlotStatus = sw }
            await #expect(throws: ChipError.status(command: "GET KEY INFO", statusWord: sw)) { try await ChipKeyGeneration.generateKey(card) }
            await #expect(throws: ChipError.status(command: "GET KEY INFO", statusWord: sw)) { try await ChipKeyGeneration.readOrGenerateKey(card) }
            #expect(card.generateCount == 0)
        }
        // La puce crée la clé à un autre index que 1 : erreur explicite, pas de relecture silencieuse.
        let elsewhere = blank { $0.generatedSlot = 2 }
        await #expect(throws: ChipError.unexpectedKeySlot(2)) { try await ChipKeyGeneration.generateKey(elsewhere) }
        #expect(elsewhere.sent.last == Infineon2Go.generateKeyAPDU)
        // GENERATE KEY refusé, ou la radio coupe pendant : l'erreur remonte.
        await #expect(throws: ChipError.status(command: "GENERATE KEY", statusWord: 0x6A84)) {
            try await ChipKeyGeneration.generateKey(blank { $0.generateStatus = 0x6A84 })
        }
        await #expect(throws: ChipError.transport("Tag connection lost")) {
            try await ChipKeyGeneration.generateKey(FakeInfineon(key: nil, pin: nil, drop: .generateKey))
        }
        // DUOX ou carte inconnue : refus, aucun GENERATE KEY.
        let duox = NotInfineon(isDuox: true)
        await #expect(throws: ChipError.keyGenerationUnsupported(ChipKind.duox.displayName)) { try await ChipKeyGeneration.generateKey(duox) }
        let unknown = NotInfineon(isDuox: false)
        await #expect(throws: ChipError.unknownChip) { try await ChipKeyGeneration.generateKey(unknown) }
        await #expect(throws: ChipError.unknownChip) { try await ChipKeyGeneration.readOrGenerateKey(unknown) }
        #expect(!(duox.sent + unknown.sent).contains(Infineon2Go.generateKeyAPDU))
    }

    // MARK: ViewModel

    @Test("La génération n'est proposée qu'après une lecture « slot 1 vide » (6A88)")
    func modelOffersGenerationOnlyForEmptySlot() async {
        let model = AdminCardReadModel(nfcAvailable: false, mockDelay: .zero)
        #expect(!model.canGenerateKey)
        await model.generateKey()
        #expect(model.state == .idle)

        model.readerChoice = .mock(.infineon)
        await model.read()
        #expect(!model.canGenerateKey)

        model.readerChoice = .mock(.noKey)
        await model.read()
        #expect(model.canGenerateKey)
        await model.generateKey()
        #expect(model.state == .generated(ChipKeyInfo(kind: .infineon2Go, publicKey: newKey, pinActive: false)))
        #expect(!model.canGenerateKey)
    }

    @Test("Carte changée entre la lecture et la génération : la garde de la session refuse")
    func modelCardSwapped() async {
        let model = AdminCardReadModel(nfcAvailable: false, mockDelay: .zero)
        model.readerChoice = .mock(.noKey)
        await model.read()
        model.readerChoice = .mock(.infineon)
        await model.generateKey()
        #expect(model.state == .failed(ChipError.keyAlreadyPresent.errorDescription!))
    }
}

// MARK: - Fausses cartes

/// Carte qui refuse l'AID Infineon : une DUOX (répond à GetVersion) ou une carte inconnue.
private final class NotInfineon: APDUTransport {
    private(set) var sent: [Data] = []
    let isDuox: Bool

    init(isDuox: Bool) { self.isDuox = isDuox }

    func send(_ apdu: Data) async throws -> APDUResponse {
        sent.append(apdu)
        if isDuox, apdu == Duox.getVersionAPDU {
            return FakeInfineon.status(0x9100, Data([0x04, 0x01, 0x01, 0xA0]) + Data(count: 24))
        }
        return FakeInfineon.status(0x6A82)
    }
}
#endif
