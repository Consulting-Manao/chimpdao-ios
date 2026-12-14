import CryptoKit
import Foundation
@testable import ChimpDAO

/// Un authentificateur en logiciel : de vraies clés P-256, des réponses WebAuthn que le contrat accepte (§5.5).
@MainActor
final class SoftwarePasskeys: PasskeyAuthenticator {
    private var keys: [Data: P256.Signing.PrivateKey] = [:]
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
        return PasskeyAttestation.Registration(
            publicKey: key.publicKey.x963Representation, credentialID: credentialID,
            relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash()
        )
    }

    func assertion(challenge: Data, allowedCredentialIDs: [Data]) async throws(PasskeyError) -> PasskeyAssertion {
        let allowed = allowedCredentialIDs.compactMap { id in keys[id].map { (id, $0) } }
        guard let (credentialID, key) = allowed.first(where: { $0.1.publicKey.x963Representation == answerWith }) ?? allowed.first else {
            throw .invalid("no allowed passkey on this authenticator")
        }
        let authenticatorData = PasskeyWebAuthn.relyingPartyIDHash()
            + Data([PasskeyWebAuthn.flagUserPresent | PasskeyWebAuthn.flagUserVerified]) + Data(count: 4)
        let clientDataJSON = PasskeyWebAuthn.clientDataPrefix(challenge: challenge) + Data(#","origin":"https://chimpdao.xyz"}"#.utf8)
        let signed = authenticatorData + Data(SHA256.hash(data: clientDataJSON))
        let der = try! key.signature(for: signed).derRepresentation
        signedWith.append(key.publicKey.x963Representation)
        return PasskeyAssertion(
            credentialID: credentialID, authenticatorData: authenticatorData, clientDataJSON: clientDataJSON,
            signature: try PasskeyWebAuthn.lowSSignature(fromDER: der), userHandle: nil
        )
    }
}
