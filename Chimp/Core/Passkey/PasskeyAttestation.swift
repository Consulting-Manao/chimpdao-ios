import Foundation

/// Lecture de l'objet d'attestation qu'iOS renvoie à la création d'une passkey, pour en extraire la
/// clé publique que le contrat stockera.
///
/// **Pourquoi ce fichier n'existe pas dans le terminal.** Un navigateur donne la clé d'une nouvelle
/// passkey directement (`getPublicKey()`, un SPKI de 91 octets que §5.4 découpe). iOS ne l'expose
/// pas : `ASAuthorizationPublicKeyCredentialRegistration` ne porte que `rawAttestationObject`, et la
/// clé est dedans, en CBOR. Ce fichier est donc l'adaptation minimale imposée par l'iPhone ;
/// le résultat est le même point SEC1 non compressé de 65 octets, `04 ‖ X ‖ Y`.
///
/// Découpage lu dans l'objet d'attestation (CBOR `{fmt, attStmt, authData}`), puis dans `authData` :
///
/// ```text
/// rpIdHash (32) ‖ flags (1) ‖ signCount (4)
///   ‖ AAGUID (16) ‖ longueur du credential id (2, grand-boutiste) ‖ credential id ‖ COSE_Key
/// ```
///
/// Le `COSE_Key` d'une clé ES256 est une table CBOR avec `1 (kty) = 2`, `3 (alg) = -7`,
/// `-1 (crv) = 1`, `-2 = X (32)` et `-3 = Y (32)`. Tout autre algorithme est refusé : le contrat ne
/// vérifie que du P-256 (`secp256r1_verify`).
enum PasskeyAttestation {
    /// Ce qu'une création de passkey apprend, une fois l'attestation lue.
    struct Registration: Equatable, Sendable {
        /// `PasskeySigner.key` : le point SEC1 de 65 octets.
        let publicKey: Data
        /// `PasskeySigner.credential_id`, tel que l'authentificateur l'a écrit dans l'attestation.
        let credentialID: Data
        /// Les 32 premiers octets de l'`authenticator_data` : à comparer au `rp_id_hash` attendu.
        let relyingPartyIDHash: Data
        /// La sortie PRF de `FeeKey.prfInput`, quand l'authentificateur la donne dès la création. Secret racine du
        /// compte de frais : jamais écrite, jamais affichée.
        var prfOutput: Data? = nil
    }

    /// Drapeau AT : l'`authenticator_data` porte les données de la nouvelle passkey.
    private static let flagAttestedCredentialData: UInt8 = 0x40
    /// Drapeau ED : des extensions suivent le `COSE_Key`.
    private static let flagExtensionData: UInt8 = 0x80

    /// Identifiant COSE de l'algorithme ES256 (ECDSA sur P-256 avec SHA-256).
    private static let coseES256 = -7

    /// Lit `rawAttestationObject` et en sort la clé, le credential id et le `rp_id_hash`.
    static func registration(fromAttestationObject object: Data) throws(PasskeyError) -> Registration {
        var reader = CBORReader(object)
        let entries = try reader.mapCount()
        var authenticatorData: [UInt8]?
        for _ in 0..<entries {
            let key = try reader.textString()
            if key == "authData" {
                authenticatorData = try reader.byteString()
            } else {
                try reader.skipValue()
            }
        }
        guard let authenticatorData else {
            throw .invalid("the attestation object has no authenticator data")
        }
        return try registration(fromAuthenticatorData: authenticatorData)
    }

    /// Même lecture, à partir de l'`authenticator_data` seul (c'est la partie que les tests fixent).
    static func registration(fromAuthenticatorData bytes: [UInt8]) throws(PasskeyError) -> Registration {
        guard bytes.count >= 37 else {
            throw .invalid("authenticator data must be at least 37 bytes, got \(bytes.count)")
        }
        let flags = bytes[32]
        guard flags & flagAttestedCredentialData != 0 else {
            throw .invalid("the authenticator data carries no new passkey")
        }
        guard bytes.count >= 55 else {
            throw .invalid("the attested credential data is truncated")
        }
        let credentialIDLength = Int(bytes[53]) << 8 | Int(bytes[54])
        guard PasskeyWebAuthn.credentialIDBytes.contains(credentialIDLength) else {
            throw .invalid("credential id must be \(PasskeyWebAuthn.credentialIDBytes.lowerBound) to \(PasskeyWebAuthn.credentialIDBytes.upperBound) bytes, got \(credentialIDLength)")
        }
        guard bytes.count >= 55 + credentialIDLength else {
            throw .invalid("the credential id is truncated")
        }
        let credentialID = Data(bytes[55..<(55 + credentialIDLength)])

        var reader = CBORReader(Data(bytes[(55 + credentialIDLength)...]))
        let publicKey = try publicKey(&reader)
        // Sans drapeau ED, le `COSE_Key` est la fin de l'`authenticator_data` : des octets en trop
        // voudraient dire qu'on a mal lu le découpage.
        if flags & flagExtensionData == 0 {
            guard reader.isAtEnd else { throw .invalid("the authenticator data has trailing bytes") }
        }
        return Registration(
            publicKey: publicKey,
            credentialID: credentialID,
            relyingPartyIDHash: Data(bytes[0..<32])
        )
    }

    /// `COSE_Key` ES256 → `04 ‖ X ‖ Y`.
    private static func publicKey(_ reader: inout CBORReader) throws(PasskeyError) -> Data {
        let entries = try reader.mapCount()
        var keyType: Int?
        var algorithm: Int?
        var curve: Int?
        var x: [UInt8]?
        var y: [UInt8]?
        for _ in 0..<entries {
            let label = try reader.integerLabel()
            switch label {
            case 1: keyType = try reader.integer()
            case 3: algorithm = try reader.integer()
            case -1: curve = try reader.integer()
            case -2: x = try reader.byteString()
            case -3: y = try reader.byteString()
            default: try reader.skipValue()
            }
        }
        guard keyType == 2 else { throw .invalid("the passkey's key is not an elliptic-curve key") }
        guard algorithm == coseES256 else {
            throw .invalid("the authenticator did not make an ES256 (P-256) key")
        }
        guard curve == 1 else { throw .invalid("the passkey's key is not on P-256") }
        guard let x, x.count == 32, let y, y.count == 32 else {
            throw .invalid("the passkey's key coordinates are not 32 bytes each")
        }
        return Data([0x04]) + Data(x) + Data(y)
    }
}

/// Lecteur CBOR minimal : juste ce qu'un objet d'attestation et un `COSE_Key` contiennent
/// (RFC 8949). Strict par choix — une longueur indéfinie, une valeur réservée ou une table tronquée
/// est une faute, pas quelque chose à enjamber. Rien d'autre dans l'app ne lit du CBOR, donc il reste
/// ici plutôt que de devenir une dépendance.
private struct CBORReader {
    private let bytes: [UInt8]
    private var index = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var isAtEnd: Bool { index >= bytes.count }

    /// En-tête d'un élément : son type majeur et sa valeur d'argument.
    private mutating func head() throws(PasskeyError) -> (major: UInt8, value: UInt64) {
        guard index < bytes.count else { throw .invalid("CBOR: ended early") }
        let initial = bytes[index]
        index += 1
        let major = initial >> 5
        let additional = initial & 0x1f
        switch additional {
        case 0...23:
            return (major, UInt64(additional))
        case 24, 25, 26, 27:
            let width = 1 << Int(additional - 24)
            guard index + width <= bytes.count else { throw .invalid("CBOR: ended early") }
            var value: UInt64 = 0
            for byte in bytes[index..<(index + width)] { value = value << 8 | UInt64(byte) }
            index += width
            return (major, value)
        default:
            throw .invalid("CBOR: unsupported or indefinite length")
        }
    }

    /// Nombre d'entrées d'une table.
    mutating func mapCount() throws(PasskeyError) -> UInt64 {
        let (major, value) = try head()
        guard major == 5 else { throw .invalid("CBOR: expected a map") }
        return value
    }

    /// Une chaîne d'octets.
    mutating func byteString() throws(PasskeyError) -> [UInt8] {
        let (major, value) = try head()
        guard major == 2 else { throw .invalid("CBOR: expected a byte string") }
        return try take(value)
    }

    /// Une chaîne de texte.
    mutating func textString() throws(PasskeyError) -> String {
        let (major, value) = try head()
        guard major == 3 else { throw .invalid("CBOR: expected a text string") }
        guard let text = String(bytes: try take(value), encoding: .utf8) else {
            throw .invalid("CBOR: a text string is not UTF-8")
        }
        return text
    }

    /// Un entier, signé ou non (type majeur 0 ou 1).
    mutating func integer() throws(PasskeyError) -> Int {
        let (major, value) = try head()
        guard value <= UInt64(Int.max) else { throw .invalid("CBOR: integer out of range") }
        switch major {
        case 0: return Int(value)
        case 1: return -1 - Int(value)
        default: throw .invalid("CBOR: expected an integer")
        }
    }

    /// L'étiquette d'une entrée de `COSE_Key` : un entier, négatif pour les champs propres à la courbe.
    mutating func integerLabel() throws(PasskeyError) -> Int { try integer() }

    /// Saute une valeur quelconque, en profondeur.
    mutating func skipValue() throws(PasskeyError) {
        let (major, value) = try head()
        switch major {
        case 0, 1, 7:
            return
        case 2, 3:
            _ = try take(value)
        case 4:
            for _ in 0..<value { try skipValue() }
        case 5:
            for _ in 0..<(value * 2) { try skipValue() }
        case 6:
            try skipValue()
        default:
            throw .invalid("CBOR: unknown major type \(major)")
        }
    }

    private mutating func take(_ count: UInt64) throws(PasskeyError) -> [UInt8] {
        guard count <= UInt64(bytes.count), index + Int(count) <= bytes.count else {
            throw .invalid("CBOR: ended early")
        }
        let slice = Array(bytes[index..<(index + Int(count))])
        index += Int(count)
        return slice
    }
}
