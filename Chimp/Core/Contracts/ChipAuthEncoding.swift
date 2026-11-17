import Foundation
import stellarsdk

/// Encodage ScVal des types partagés des contrats (ARCHITECTURE §2.2).
/// Portage de `reference/terminal/src/chain/chip-auth.ts` : `scCurve`, `scUpgradePolicy`, `scMap`,
/// `scChipAuthK1`, `scChipAuthR1`, `scCardSigner`. Octets comparés au terminal dans les tests.
enum ChipAuthEncoding {
    /// `Curve` : `Vec[Symbol("Secp256k1")]` ou `Vec[Symbol("Secp256r1")]`.
    static func curve(_ curve: ChipCurve) -> SCValXDR {
        .vec([.symbol(curve == .p256 ? "Secp256r1" : "Secp256k1")])
    }

    /// `UpgradePolicy` : `Vec[Symbol("Managed")]` ou `Vec[Symbol("Manual")]`.
    static func upgradePolicy(managed: Bool) -> SCValXDR {
        .vec([.symbol(managed ? "Managed" : "Manual")])
    }

    /// Map Soroban : les clés doivent être triées (ordre des chaînes, comme `scMap` du terminal).
    static func map(_ entries: [(key: String, value: SCValXDR)]) -> SCValXDR {
        let sorted = entries.sorted { $0.key < $1.key }
        return .map(sorted.map { SCMapEntryXDR(key: .symbol($0.key), val: $0.value) })
    }

    /// `ChipAuth::Secp256k1(Secp256k1Auth { signature, recovery_id })`.
    static func chipAuthSecp256k1(signature: Data, recoveryID: UInt32) throws(ChipError) -> SCValXDR {
        guard signature.count == 64 else { throw .malformedResponse("signature must be 64 bytes, got \(signature.count)") }
        return .vec([
            .symbol("Secp256k1"),
            map([("recovery_id", .u32(recoveryID)), ("signature", .bytes(signature))]),
        ])
    }

    /// `ChipAuth::Secp256r1(Secp256r1Auth { signature, rnd_b })`.
    static func chipAuthSecp256r1(signature: Data, rndB: Data) throws(ChipError) -> SCValXDR {
        guard rndB.count == 16 else { throw .malformedResponse("rnd_b must be 16 bytes, got \(rndB.count)") }
        guard signature.count == 64 else { throw .malformedResponse("signature must be 64 bytes, got \(signature.count)") }
        return .vec([
            .symbol("Secp256r1"),
            map([("rnd_b", .bytes(rndB)), ("signature", .bytes(signature))]),
        ])
    }

    /// `AccountAuth { auth, key }` : signature d'une entrée du Main account (`accountChipSignature` de `chip-auth.ts`).
    /// La clé ne fait que *désigner* la carte qui a signé : le compte vérifie la signature contre sa propre copie
    /// de cette clé (erreur `#501` si la carte n'est pas dans le compte, `#502` si la signature ne correspond pas).
    static func accountAuth(publicKey: ChipPublicKey, chipAuth: SCValXDR) -> SCValXDR {
        accountAuth(key: publicKey.bytes, chipAuth: chipAuth)
    }

    /// Même valeur, à partir de la clé brute : une passkey n'est pas une puce, sa clé est un point SEC1
    /// de 65 octets sans ``ChipPublicKey``. Une preuve `Webauthn` est cherchée dans l'ensemble des
    /// passkeys seulement, une preuve de carte dans celui des cartes : une clé d'un ensemble n'est
    /// jamais acceptée depuis l'autre (CLIENT-INTEGRATION §4).
    static func accountAuth(key: Data, chipAuth: SCValXDR) -> SCValXDR {
        map([("auth", chipAuth), ("key", .bytes(key))])
    }

    /// `AccountProof::Webauthn(WebauthnAuth { authenticator_data, client_data_json, signature })`.
    /// Portage de `scAccountProofWebauthn` de `reference/terminal/src/chain/passkey/account-proof.ts`.
    static func accountProofWebauthn(
        authenticatorData: Data,
        clientDataJSON: Data,
        signature: Data
    ) throws(PasskeyError) -> SCValXDR {
        guard signature.count == 64 else {
            throw .invalid("signature must be 64 bytes, got \(signature.count)")
        }
        guard authenticatorData.count >= 37 else {
            throw .invalid("authenticator data must be at least 37 bytes, got \(authenticatorData.count)")
        }
        return .vec([
            .symbol("Webauthn"),
            map([
                ("authenticator_data", .bytes(authenticatorData)),
                ("client_data_json", .bytes(clientDataJSON)),
                ("signature", .bytes(signature)),
            ]),
        ])
    }

    /// `AccountAuth` complet pour une assertion de passkey : la valeur qui va dans la case `signature`
    /// d'une entrée d'autorisation Soroban (`passkeyAccountAuth` du terminal).
    static func passkeyAccountAuth(
        publicKey: Data,
        authenticatorData: Data,
        clientDataJSON: Data,
        signature: Data
    ) throws(PasskeyError) -> SCValXDR {
        try checkPasskeyKey(publicKey)
        return accountAuth(
            key: publicKey,
            chipAuth: try accountProofWebauthn(
                authenticatorData: authenticatorData,
                clientDataJSON: clientDataJSON,
                signature: signature
            )
        )
    }

    /// `PasskeySigner { credential_id, key, rp_id_hash }` : l'argument d'`add_passkey` et l'élément de
    /// l'ensemble des passkeys du constructeur (`passkeySignerScVal` du terminal).
    static func passkeySigner(
        publicKey: Data,
        credentialID: Data,
        relyingPartyIDHash: Data
    ) throws(PasskeyError) -> SCValXDR {
        try checkPasskeyKey(publicKey)
        guard PasskeyWebAuthn.credentialIDBytes.contains(credentialID.count) else {
            throw .invalid("credential id must be \(PasskeyWebAuthn.credentialIDBytes.lowerBound) to \(PasskeyWebAuthn.credentialIDBytes.upperBound) bytes, got \(credentialID.count)")
        }
        guard relyingPartyIDHash.count == 32 else {
            throw .invalid("rp_id_hash must be 32 bytes, got \(relyingPartyIDHash.count)")
        }
        return map([
            ("credential_id", .bytes(credentialID)),
            ("key", .bytes(publicKey)),
            ("rp_id_hash", .bytes(relyingPartyIDHash)),
        ])
    }

    /// Même valeur, à partir d'une ``PasskeySigner``.
    static func passkeySigner(_ signer: PasskeySigner) throws(PasskeyError) -> SCValXDR {
        try passkeySigner(
            publicKey: signer.publicKey,
            credentialID: signer.credentialID,
            relyingPartyIDHash: signer.relyingPartyIDHash
        )
    }

    private static func checkPasskeyKey(_ key: Data) throws(PasskeyError) {
        guard key.count == 65, key.first == 0x04 else {
            throw .invalid("passkey key must be a 65-byte uncompressed SEC1 point")
        }
    }

    /// `CardSigner { curve, key }` : une carte dans un Chimp account.
    static func cardSigner(publicKey: ChipPublicKey, curve: ChipCurve) -> SCValXDR {
        map([("curve", self.curve(curve)), ("key", .bytes(publicKey.bytes))])
    }
}
