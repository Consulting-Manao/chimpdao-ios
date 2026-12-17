import CryptoKit
import Foundation
import stellarsdk

/// Pourquoi un appel passkey a échoué, nommé pour qu'un écran puisse le formuler sans lire un message
/// (`PasskeyFault` du terminal, formulations de
/// CLIENT-INTEGRATION §10 « Client-side faults »).
nonisolated enum PasskeyFault: Equatable, Sendable {
    /// Ce téléphone ne sait pas faire de passkey (pas de code d'accès, API absente).
    case unsupported
    /// La personne a fermé la feuille du système.
    case cancelled
    /// Demandée pour ce téléphone seul (`onlyHere`), aucune passkey permise n'y est. iOS rend la même erreur quand la
    /// personne ferme la feuille : dans les deux cas, la suite est d'en créer une ici.
    case notHere
    /// La feuille est restée ouverte trop longtemps (§11 : 60 s).
    case timeout
    /// La réponse de l'authentificateur est inutilisable : c'est ici que tombent les refus
    /// que le contrat ferait de son côté (§5.5), mais avec une raison.
    case invalid
}

/// Une faute passkey. Jamais avalée : elle remonte jusqu'à l'écran (par analogie avec `ChipError`).
nonisolated struct PasskeyError: Error, Equatable, Sendable {
    let fault: PasskeyFault
    let reason: String

    static func invalid(_ reason: String) -> PasskeyError { PasskeyError(fault: .invalid, reason: reason) }
}

/// `PasskeySigner { key, credential_id, rp_id_hash }` : une passkey telle que le compte la garde
/// (CLIENT-INTEGRATION §4). Les trois valeurs sont publiques ; la clé privée ne quitte jamais
/// l'authentificateur, exactement comme celle d'une carte ne quitte jamais sa puce.
nonisolated struct PasskeySigner: Equatable, Sendable {
    /// Point SEC1 non compressé de 65 octets, `04 ‖ X ‖ Y`.
    let publicKey: Data
    let credentialID: Data
    let relyingPartyIDHash: Data

    /// Ce qu'une création de passkey vient d'apprendre, pris tel quel.
    init(_ registration: PasskeyAttestation.Registration) {
        publicKey = registration.publicKey
        credentialID = registration.credentialID
        relyingPartyIDHash = registration.relyingPartyIDHash
    }

    init(publicKey: Data, credentialID: Data, relyingPartyIDHash: Data) {
        self.publicKey = publicKey
        self.credentialID = credentialID
        self.relyingPartyIDHash = relyingPartyIDHash
    }
}

/// Fonctions pures de WebAuthn pour le signataire passkey : aucune entrée/sortie, aucune API du système,
/// aucun stockage. Portage du terminal.
///
/// Trois écarts assumés par rapport au terminal :
///
/// - **Le `rpId` est toujours `chimpdao.xyz`.** Le terminal choisit entre le domaine et `localhost`
///   selon l'hôte qui a servi la page (`rpIdFor`) ; une app iOS ne sert aucune page, son `rpId` vient
///   du fichier d'association du domaine. Une passkey est liée à son `rpId` **à vie** : une passkey
///   créée sous un autre identifiant est perdue pour toujours, donc aucune variante par build.
/// - **La clé publique se lit dans l'objet d'attestation**, pas dans un `getPublicKey()` : iOS n'expose
///   pas la clé d'une passkey (`ASAuthorizationPublicKeyCredentialRegistration` n'a que
///   `rawAttestationObject`). Le chemin SPKI de §5.4 ne s'applique donc pas ; voir ``PasskeyAttestation``,
///   dont le résultat est le même point SEC1 de 65 octets.
/// - **Le low-S réutilise ``SignatureEncoding``**, déjà paramétré par courbe et déjà porteur de l'ordre
///   de P-256 : une seule normalisation low-S pour les cartes et les passkeys.
enum PasskeyWebAuthn {
    /// Le domaine sous lequel **toutes** les passkeys de l'app sont créées. Permanent (§5.1).
    nonisolated static let relyingPartyID = "chimpdao.xyz"

    /// Taille du `user.id` WebAuthn que cette app écrit : `salt ‖ identifiant du compte` (§5.3).
    static let userHandleBytes = 64
    /// Une poignée de naissance ne porte que le sel (32 octets) ; celle d'une passkey ajoutée à un compte qui existe
    /// porte `salt ‖ compte` (64).
    static let handleLengths: Set<Int> = [32, 64]
    /// Taille d'un `salt` et d'un identifiant de contrat brut.
    static let halfHandle = 32
    /// Longueurs d'un `credential_id` que le contrat accepte (§11, erreur `#510`).
    static let credentialIDBytes = 1...255
    /// Nombre de passkeys qu'un compte peut tenir (`MAX_PASSKEYS` de `contracts/account/src/lib.rs`,
    /// §11, erreur `#509`). **Trois** depuis le commit `6fd7523` des contrats (« three passkeys at most ») :
    /// l'ancienne valeur de huit est périmée. Compté avant la feuille des passkeys, pour ne
    /// pas créer une passkey que le compte refuserait ensuite.
    static let maxPasskeys = 3
    /// Longueurs d'`authenticator_data` que le contrat accepte (§11).
    static let authenticatorDataBytes = 37...512
    /// Longueur maximale de `client_data_json` que le contrat accepte (§11).
    static let maxClientDataJSONBytes = 1024

    /// Drapeau « utilisateur présent » (UP) dans `authenticator_data[32]`.
    static let flagUserPresent: UInt8 = 0x01
    /// Drapeau « utilisateur vérifié » (UV). Le contrat exige les deux (§5.5, point 2).
    static let flagUserVerified: UInt8 = 0x04

    // MARK: Partie dépendante (relying party)

    /// `sha256(rpId)` : les 32 premiers octets de l'`authenticator_data`, et le `rp_id_hash` stocké.
    static func relyingPartyIDHash(_ relyingPartyID: String = relyingPartyID) -> Data {
        Data(SHA256.hash(data: Data(relyingPartyID.utf8)))
    }

    // MARK: base64url

    /// RFC 4648 §5, sans remplissage : la forme que WebAuthn met dans `clientDataJSON.challenge`.
    static func base64urlEncoded(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// `{"type":"webauthn.get","challenge":"<b64url>"` : le préfixe exact que le contrat impose.
    /// Il compare des octets, sans lire le JSON : un client qui sérialise les champs dans un autre
    /// ordre échoue, et c'est voulu (§5.7).
    static func clientDataPrefix(challenge: Data) -> Data {
        Data(#"{"type":"webauthn.get","challenge":""#.utf8)
            + Data(base64urlEncoded(challenge).utf8)
            + Data(#"""#.utf8)
    }

    // MARK: Vérifications de la réponse (§5.5)

    /// Les trois premières vérifications de §5.5, celles que le contrat refera : taille et `rp_id_hash`
    /// de l'`authenticator_data`, drapeaux UP et UV, préfixe exact du `clientDataJSON`. Les faire ici
    /// transforme un refus du contrat (`#502`, ou une transaction qui « trappe ») en une erreur avec
    /// une raison, **avant** de construire la transaction.
    static func checkAssertion(
        authenticatorData: Data,
        clientDataJSON: Data,
        challenge: Data,
        relyingPartyIDHash: Data
    ) throws(PasskeyError) {
        guard challenge.count == 32 else {
            throw .invalid("the payload to sign must be 32 bytes, got \(challenge.count)")
        }
        guard authenticatorDataBytes.contains(authenticatorData.count) else {
            throw .invalid("authenticator data must be \(authenticatorDataBytes.lowerBound) to \(authenticatorDataBytes.upperBound) bytes, got \(authenticatorData.count)")
        }
        guard relyingPartyIDHash.count == 32 else {
            throw .invalid("rp_id_hash must be 32 bytes, got \(relyingPartyIDHash.count)")
        }
        guard authenticatorData.prefix(32) == relyingPartyIDHash else {
            throw .invalid("the passkey belongs to a different site")
        }
        let flags = authenticatorData[authenticatorData.startIndex + 32]
        guard flags & flagUserPresent != 0, flags & flagUserVerified != 0 else {
            throw .invalid("the passkey did not confirm the user (presence and verification)")
        }
        guard clientDataJSON.count <= maxClientDataJSONBytes else {
            throw .invalid("client data json must be at most \(maxClientDataJSONBytes) bytes, got \(clientDataJSON.count)")
        }
        let prefix = clientDataPrefix(challenge: challenge)
        guard clientDataJSON.count >= prefix.count, clientDataJSON.prefix(prefix.count) == prefix else {
            throw .invalid("the passkey signed something other than this request")
        }
    }

    /// Quatrième vérification de §5.5 : si la réponse nomme une autre passkey que celles demandées,
    /// la refuser. `allowed` vide = connexion « découvrable » (§5.9), le seul cas sans liste.
    static func checkCredentialID(_ credentialID: Data, allowed: [Data]) throws(PasskeyError) {
        guard credentialIDBytes.contains(credentialID.count) else {
            throw .invalid("credential id must be \(credentialIDBytes.lowerBound) to \(credentialIDBytes.upperBound) bytes, got \(credentialID.count)")
        }
        guard allowed.isEmpty || allowed.contains(credentialID) else {
            throw .invalid("a different passkey answered than the one requested")
        }
    }

    // MARK: Signature (§5.6)

    /// Signature DER d'un authentificateur → `r ‖ s` brut de 64 octets, **puis** low-S.
    ///
    /// Analyse stricte, volontairement plus sévère que ``SignatureEncoding/rawSignature(fromDER:)``
    /// (qui sert les puces, dont les réponses sont déjà cadrées par le bridge) : un authentificateur
    /// est une entrée extérieure, et §5.6 demande de refuser une valeur vide, négative, nulle, plus
    /// longue que 32 octets, hors de l'intervalle `]0, n[`, ou suivie d'octets en trop.
    static func lowSSignature(fromDER der: Data) throws(PasskeyError) -> Data {
        let raw = try rawSignature(fromDER: der)
        let s = [UInt8](raw.suffix(32))
        guard SignatureEncoding.compare(s, SignatureEncoding.p256Order) < 0 else {
            throw .invalid("signature s is out of range")
        }
        do {
            return try SignatureEncoding.lowS(raw, curve: .p256)
        } catch {
            throw .invalid("signature is unusable: \(error)")
        }
    }

    /// `SEQUENCE { INTEGER r, INTEGER s }` → `r ‖ s`, longueurs courtes seulement (une signature
    /// P-256 fait au plus 72 octets). Sans normalisation : ``lowSSignature(fromDER:)`` l'enchaîne.
    static func rawSignature(fromDER der: Data) throws(PasskeyError) -> Data {
        let bytes = [UInt8](der)
        guard bytes.count >= 8, bytes.count <= 72, bytes[0] == 0x30 else {
            throw .invalid("not a DER signature")
        }
        guard bytes[1] < 0x80, Int(bytes[1]) == bytes.count - 2 else {
            throw .invalid("DER signature has a bad length")
        }
        var index = 2
        var parts = Data()
        for what in ["r", "s"] {
            guard index + 2 <= bytes.count, bytes[index] == 0x02 else {
                throw .invalid("DER \(what) is not an INTEGER")
            }
            let length = Int(bytes[index + 1])
            guard length < 0x80, index + 2 + length <= bytes.count else {
                throw .invalid("DER \(what) has a bad length")
            }
            parts += try integer(Array(bytes[(index + 2)..<(index + 2 + length)]), what)
            index += 2 + length
        }
        guard index == bytes.count else { throw .invalid("DER signature has trailing bytes") }
        return parts
    }

    /// Un corps d'INTEGER DER → 32 octets grand-boutistes.
    private static func integer(_ body: [UInt8], _ what: String) throws(PasskeyError) -> Data {
        guard let first = body.first else { throw .invalid("DER \(what) is empty") }
        guard first < 0x80 else { throw .invalid("DER \(what) is negative") }
        let value = Array(body.drop(while: { $0 == 0 }))
        guard !value.isEmpty else { throw .invalid("DER \(what) is zero") }
        guard value.count <= 32 else { throw .invalid("DER \(what) is longer than 32 bytes") }
        return Data(repeating: 0, count: 32 - value.count) + Data(value)
    }

    // MARK: Poignée utilisateur (§5.3)

    /// `salt ‖ identifiant du compte` : les 64 octets du `user.id` WebAuthn.
    ///
    /// Une passkey est créée **avant** que le compte qu'elle signera existe, donc la poignée porte ce
    /// qu'un autre téléphone devra retrouver à partir de la seule passkey : le `salt` de 32 octets rend
    /// le déploiement reprenable (l'adresse est `predict(compte de frais, salt)`), et l'identifiant du
    /// contrat permet à une connexion de lire le compte dans `userHandle[32..64]` sans rien recalculer.
    /// Les deux moitiés sont des faits publics de la chaîne : aucun secret, aucune donnée personnelle.
    static func userHandle(salt: Data, contractID: Data) throws(PasskeyError) -> Data {
        guard salt.count == halfHandle else { throw .invalid("salt must be \(halfHandle) bytes, got \(salt.count)") }
        guard contractID.count == halfHandle else {
            throw .invalid("contract id must be \(halfHandle) bytes, got \(contractID.count)")
        }
        return salt + contractID
    }

    /// Inverse de ``userHandle(salt:contractID:)``.
    static func decodeUserHandle(_ handle: Data) throws(PasskeyError) -> (salt: Data, contractID: Data) {
        guard handle.count == userHandleBytes else {
            throw .invalid("user handle must be \(userHandleBytes) bytes, got \(handle.count)")
        }
        return (Data(handle.prefix(halfHandle)), Data(handle.suffix(halfHandle)))
    }

    /// La poignée pour un `salt` et l'adresse `C…` qu'il prédit.
    static func userHandle(salt: Data, account: String) throws(PasskeyError) -> Data {
        guard account.hasPrefix("C"), let id = try? account.decodeContractId(), id.count == halfHandle else {
            throw .invalid("not a contract address")
        }
        return try userHandle(salt: salt, contractID: id)
    }

    /// Le compte qu'une poignée nomme, en adresse `C…`.
    static func account(ofUserHandle handle: Data) throws(PasskeyError) -> String {
        let contractID = try decodeUserHandle(handle).contractID
        guard let address = try? contractID.encodeContractId() else {
            throw .invalid("user handle does not name a contract")
        }
        return address
    }
}
