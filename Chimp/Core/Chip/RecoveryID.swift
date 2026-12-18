import Foundation
import P256K

/// Le `recovery_id` d'une signature Infineon trouvé **sur le téléphone** : celui (0 à 3) qui redonne la clé de la carte.
/// Sert quand il n'y a rien à simuler : la preuve de possession d'une carte (`CardPossession`), et une transaction venue
/// d'ailleurs à qui il manque encore d'autres signatures (Réglages › Sign a transaction). Les paiements gardent leur
/// recherche par simulation (`RecoveryIDSearch`).
///
/// Aucun `recovery_id` ne redonne la clé : on refuse plutôt que d'en deviner un, une signature fausse ne part jamais.
enum RecoveryID {
    static func of(signature: Data, digest: Data, publicKey: ChipPublicKey) throws -> UInt32 {
        guard signature.count == 64, digest.count == 32 else {
            throw ChipError.malformedResponse("expected a 64-byte signature over a 32-byte digest")
        }
        let hashed = try HashDigest([UInt8](digest))
        for id: Int32 in 0...3 {
            guard let candidate = try? P256K.Recovery.ECDSASignature(compactRepresentation: signature, recoveryId: id),
                  let recovered = try? P256K.Recovery.PublicKey(hashed, signature: candidate, format: .uncompressed)
            else { continue }
            if recovered.dataRepresentation == publicKey.bytes { return UInt32(id) }
        }
        throw ChipError.malformedResponse("no recovery id gives back the card's key")
    }
}
