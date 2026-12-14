import Foundation
import stellarsdk

/// Une passkey du Main a signé une autorisation : sa clé (celle que le compte liste) et sa réponse WebAuthn.
struct PasskeySignature: Equatable, Sendable {
    /// Point SEC1 de 65 octets, tel que `passkeys()` le liste.
    let key: Data
    let assertion: PasskeyAssertion

    /// `AccountAuth { key, Webauthn {…} }`, la valeur de la case `signature` de l'entrée.
    func accountAuth() throws(PasskeyError) -> SCValXDR {
        try ChipAuthEncoding.passkeyAccountAuth(
            publicKey: key, authenticatorData: assertion.authenticatorData,
            clientDataJSON: assertion.clientDataJSON, signature: assertion.signature
        )
    }
}

/// Qui a signé pour le Main. Cartes et passkeys sont des pairs (CLIENT-INTEGRATION §5.11) : n'importe lequel suffit.
enum MainSignature: Equatable, Sendable {
    case card(CardSignatures)
    case passkey(PasskeySignature)
}

/// Faire signer une autorisation du Main par l'une de ses passkeys (CLIENT-INTEGRATION §5.5, terminal
/// `passkeyAccountSigner`) : le hash de l'autorisation est le défi WebAuthn, et seules les passkeys que le compte liste
/// pour ce site sont proposées à la feuille du système.
enum PasskeyMainSigning {
    /// Les passkeys du compte que ce site peut faire signer. Une passkey d'un autre `rp_id` n'échouerait qu'à la feuille.
    static func usable(_ listed: [PasskeySigner]) -> [PasskeySigner] {
        listed.filter { $0.relyingPartyIDHash == PasskeyWebAuthn.relyingPartyIDHash() }
    }

    /// La feuille du système, puis la clé de la passkey qui a répondu (son `credential_id` dit laquelle).
    @MainActor
    static func sign(digest: Data, passkeys: [PasskeySigner], authenticator: any PasskeyAuthenticator) async throws -> PasskeySignature {
        let candidates = usable(passkeys)
        guard !candidates.isEmpty else { throw PasskeyError.invalid("this account has no passkey for this app") }
        let assertion = try await authenticator.assertion(challenge: digest, allowedCredentialIDs: candidates.map(\.credentialID))
        guard let signer = candidates.first(where: { $0.credentialID == assertion.credentialID }) else {
            throw PasskeyError.invalid("a different passkey answered than the ones requested")
        }
        return PasskeySignature(key: signer.publicKey, assertion: assertion)
    }
}
