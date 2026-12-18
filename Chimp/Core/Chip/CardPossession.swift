import CryptoKit
import Foundation

/// Preuve de possession : la puce signe un défi aléatoire tout neuf, et on vérifie la signature contre la clé
/// publique qu'elle a annoncée. Faite **avant** de déployer un Main account, pour que le payeur de frais ne paie
/// jamais pour une clé simplement annoncée. Portage de `verifyCardPossession`.
///
/// Les deux courbes se vérifient sur le téléphone, comme le terminal : DUOX (P-256) avec CryptoKit, Infineon (secp256k1)
/// en retrouvant la clé de la carte (`RecoveryID`). Revue de sécurité F-02fca3b4d8 : pour Infineon, une simulation de
/// `nfc-nft.verify_for_card` tranchait, et un RPC menteur pouvait approuver une clé que la carte ne tient pas.
enum CardPossession {
    enum PossessionError: Error, Equatable, LocalizedError {
        /// La signature ne correspond pas à la clé annoncée par la carte.
        case signatureMismatch

        var errorDescription: String? { "Card check failed: the signature doesn't match this card." }
    }

    /// Défi : 32 octets aléatoires (`crypto.getRandomValues(new Uint8Array(32))`).
    static func challenge() -> Data {
        SorobanAuth.randomBytes(count: 32)
    }

    /// Ce que la DUOX signe réellement pour un défi (Internal Authenticate) : `F0F0 ‖ 8000 ‖ RndB(16) ‖ défi[0..16]`.
    /// Le terminal reçoit ce préimage du bridge et vérifie qu'il contient bien *son* défi ; ici on le reconstruit
    /// à partir de notre propre défi, ce qui fait la même vérification.
    static func p256Payload(rndB: Data, challenge: Data) -> Data {
        Data([0xF0, 0xF0, 0x80, 0x00]) + rndB + challenge.prefix(16)
    }

    /// Vérification locale DUOX : `p256.verify(signature, sha256(payload), clé)`, sans exigence low-S.
    static func verifyP256(publicKey: ChipPublicKey, challenge: Data, signature: Data, rndB: Data) throws {
        guard rndB.count == 16, signature.count == 64, challenge.count == 32 else { throw PossessionError.signatureMismatch }
        let key: P256.Signing.PublicKey
        let ecdsa: P256.Signing.ECDSASignature
        do {
            key = try P256.Signing.PublicKey(x963Representation: publicKey.bytes)
            ecdsa = try P256.Signing.ECDSASignature(rawRepresentation: signature)
        } catch {
            throw PossessionError.signatureMismatch
        }
        let digest = SHA256.hash(data: p256Payload(rndB: rndB, challenge: challenge))
        guard key.isValidSignature(ecdsa, for: digest) else { throw PossessionError.signatureMismatch }
    }

    /// Vérifie la signature du défi. Renvoie le `recovery_id` qui redonne la clé de la carte (Infineon).
    @discardableResult
    static func verify(card: ChipKeyInfo, challenge: Data, signed: ChipSignedDigest) throws -> UInt32? {
        switch (card.curve, signed) {
        case (.p256, .p256(let signature, let rndB)):
            try verifyP256(publicKey: card.publicKey, challenge: challenge, signature: signature, rndB: rndB)
            return nil
        case (.secp256k1, .secp256k1(let signature)):
            guard let recoveryID = try? RecoveryID.of(signature: signature, digest: challenge, publicKey: card.publicKey) else {
                throw PossessionError.signatureMismatch
            }
            return recoveryID
        default:
            throw PossessionError.signatureMismatch
        }
    }
}
