import CoreNFC
import Foundation

extension ChipSigning {
    /// Débloquer une carte et lui redonner un PIN, dans une seule session NFC : UNLOCK PIN **efface** le PIN (bibliothèque
    /// Infineon, `examples/modify-pin/README.md` : « After using this command there will be no PIN on the card »), donc
    /// SET PIN suit dans le même tap, pour qu'aucune carte ne reste sans PIN entre deux taps.
    ///
    /// Une carte déjà sans PIN (tap précédent interrompu) ne reçoit **pas** le PUK : on lui donne seulement son PIN.
    /// Renvoie le nouveau PUK. Si la réponse à UNLOCK PIN ou à SET PIN se perd : `UnlockPINOutcomeUnknown`.
    static func unlockAndSetPIN(_ transport: some APDUTransport, expectedKey: ChipPublicKey, puk: Data, newPIN: String) async throws -> Data {
        _ = try Infineon2Go.setPINAPDU(pin: newPIN)
        do { try await unlockPIN(transport, expectedKey: expectedKey, puk: puk) } catch ChipError.pinNotSet {}
        do {
            return try await Infineon2Go.setPIN(transport, pin: newPIN)
        } catch {
            throw UnlockPINOutcomeUnknown(underlying: error as? ChipError ?? .transport(error.localizedDescription))
        }
    }

    /// Après une réponse perdue : lit la carte **sans jamais envoyer de PUK**. Sans PIN, le déblocage a eu lieu : on lui
    /// donne son PIN (nouveau PUK). Avec un PIN, on essaie le nouveau : accepté, c'est SET PIN qui a abouti (son PUK est
    /// perdu, `nil`) ; refusé, le déblocage n'a pas eu lieu (`pinLocked` ou `wrongPIN`).
    static func settlePIN(_ transport: some APDUTransport, expectedKey: ChipPublicKey, newPIN: String) async throws -> Data? {
        _ = try Infineon2Go.setPINAPDU(pin: newPIN)
        let card = try await ChipDetector.readKey(transport)
        guard card.publicKey == expectedKey else { throw ChipError.wrongCard }
        guard card.kind == .infineon2Go else { throw ChipError.pinUnsupported }
        guard card.pinActive else { return try await Infineon2Go.setPIN(transport, pin: newPIN) }
        try await Infineon2Go.verifyPIN(transport, pin: newPIN)
        return nil
    }
}

/// Les deux taps du déblocage, derrière une interface pour que le parcours se teste sur une carte simulée.
protocol CardUnlocking {
    func unlock(expectedKey: ChipPublicKey, puk: Data, newPIN: String) async throws -> Data
    func settle(expectedKey: ChipPublicKey, newPIN: String) async throws -> Data?
}

struct NFCCardUnlocking: CardUnlocking {
    func unlock(expectedKey: ChipPublicKey, puk: Data, newPIN: String) async throws -> Data {
        try await NFCTagSession.run(
            alertMessage: String(localized: "Keep your card still until it's done."),
            successMessage: String(localized: "Card unlocked.")
        ) { transport in
            try await ChipSigning.unlockAndSetPIN(transport, expectedKey: expectedKey, puk: puk, newPIN: newPIN)
        }
    }

    func settle(expectedKey: ChipPublicKey, newPIN: String) async throws -> Data? {
        try await NFCTagSession.run(
            alertMessage: String(localized: "Keep your card still until it's done."),
            successMessage: String(localized: "Card read.")
        ) { transport in
            try await ChipSigning.settlePIN(transport, expectedKey: expectedKey, newPIN: newPIN)
        }
    }
}

#if DESIGN_CATALOG
/// Simulateur sans NFC : le déblocage réussit avec un code factice.
struct MockCardUnlocking: CardUnlocking {
    func unlock(expectedKey: ChipPublicKey, puk: Data, newPIN: String) async throws -> Data {
        try await Task.sleep(for: .milliseconds(700))
        return MockChipSigner.fakePUK
    }

    func settle(expectedKey: ChipPublicKey, newPIN: String) async throws -> Data? {
        try await Task.sleep(for: .milliseconds(700))
        return MockChipSigner.fakePUK
    }
}
#endif
