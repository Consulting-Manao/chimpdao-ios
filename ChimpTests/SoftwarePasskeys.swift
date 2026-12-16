import CryptoKit
import Foundation
@testable import ChimpDAO

/// Un authentificateur en logiciel : de vraies clés P-256, des réponses WebAuthn que le contrat accepte (§5.5).
@MainActor
final class SoftwarePasskeys: PasskeyAuthenticator {
    private var keys: [Data: P256.Signing.PrivateKey] = [:]
    /// Le `user.id` de chaque passkey créée, rendu à l'assertion comme le fait iOS.
    private var handles: [Data: Data] = [:]
    /// La passkey qui répond quand plusieurs sont permises ; sinon la première.
    var answerWith: Data?
    private(set) var signedWith: [Data] = []

    /// Une passkey que ce faux authentificateur détient, telle qu'un compte la listerait (`passkeys()`).
    func signer() -> PasskeySigner {
        let key = P256.Signing.PrivateKey()
        let credentialID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        keys[credentialID] = key
        return PasskeySigner(publicKey: key.publicKey.x963Representation, credentialID: credentialID, relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash())
    }

    func createPasskey(userHandle: Data, displayName: String) async throws(PasskeyError) -> PasskeyAttestation.Registration {
        let key = P256.Signing.PrivateKey()
        let credentialID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        keys[credentialID] = key
        handles[credentialID] = userHandle
        return PasskeyAttestation.Registration(
            publicKey: key.publicKey.x963Representation, credentialID: credentialID,
            relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash(), prfOutput: prfOutput(key, FeeKey.prfInput)
        )
    }

    func assertion(challenge: Data, allowedCredentialIDs: [Data], prf: Data?, onlyHere: Bool) async throws(PasskeyError) -> PasskeyAssertion {
        // Liste vide : la connexion découvrable, où toutes les passkeys de l'authentificateur sont proposées.
        let ids = allowedCredentialIDs.isEmpty ? Array(keys.keys) : allowedCredentialIDs
        let allowed = ids.compactMap { id in keys[id].map { (id, $0) } }
        guard let (credentialID, key) = allowed.first(where: { $0.1.publicKey.x963Representation == answerWith }) ?? allowed.first else {
            // Comme iOS avec `preferImmediatelyAvailableCredentials` : un refus tout de suite, sans feuille.
            throw onlyHere ? PasskeyError(fault: .notHere, reason: "no allowed passkey here") : .invalid("no allowed passkey on this authenticator")
        }
        let authenticatorData = PasskeyWebAuthn.relyingPartyIDHash()
            + Data([PasskeyWebAuthn.flagUserPresent | PasskeyWebAuthn.flagUserVerified]) + Data(count: 4)
        let clientDataJSON = PasskeyWebAuthn.clientDataPrefix(challenge: challenge) + Data(#","origin":"https://chimpdao.xyz"}"#.utf8)
        let signed = authenticatorData + Data(SHA256.hash(data: clientDataJSON))
        let der = try! key.signature(for: signed).derRepresentation
        signedWith.append(key.publicKey.x963Representation)
        return PasskeyAssertion(
            credentialID: credentialID, authenticatorData: authenticatorData, clientDataJSON: clientDataJSON,
            signature: try PasskeyWebAuthn.lowSSignature(fromDER: der), userHandle: handles[credentialID],
            prfOutput: prf.map { prfOutput(key, $0) }
        )
    }

    /// Comme un authentificateur : un secret par passkey, la même sortie pour la même entrée.
    private func prfOutput(_ key: P256.Signing.PrivateKey, _ input: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: key.rawRepresentation)))
    }
}
