import Foundation
import stellarsdk

/// Qui peut approuver un appel. Le Main : ses cartes et ses passkeys, des pairs (CLIENT-INTEGRATION §5.11) ; n'importe
/// lequel suffit, pour tout ce que le Main fait. Le wallet d'une carte (Pocket) : sa carte, seule.
struct Approvers: Equatable, Sendable {
    var cards: [ChipPublicKey]
    /// Les passkeys que cette app peut faire signer (celles de son `rp_id`) ; aucune pour une Pocket.
    var passkeys: [PasskeySigner] = []

    var route: ApprovalRoute {
        passkeys.isEmpty ? .card : cards.isEmpty ? .passkey : .choice
    }
}

/// Comment une approbation se demande, partout pareil : une carte (PIN s'il en faut un, tap), une passkey (la feuille du
/// système), ou, quand le compte a les deux, le choix, sans que l'une passe avant l'autre.
enum ApprovalRoute: Equatable, Sendable {
    case card
    case passkey
    case choice
}

/// Une approbation : une carte a signé, ou une passkey du Main.
enum Approval: Equatable, Sendable {
    case card(CardSignatures)
    case passkey(PasskeySignature)
}

/// Une passkey du Main a signé une autorisation : sa clé (celle que le compte liste) et sa réponse WebAuthn.
struct PasskeySignature: Equatable, Sendable {
    /// Point SEC1 de 65 octets, tel que `passkeys()` le liste.
    let key: Data
    let assertion: PasskeyAssertion
}

extension Approval {
    /// Ce qui va dans la case `signature` de l'entrée, une fois vérifié que l'approbation vient de `approvers` (refus avant
    /// tout envoi). Carte : `ChipAuth` tel quel pour une Pocket, `AccountAuth { auth, key }` pour le Main ; la puce
    /// secp256k1 ne dit pas son `recovery_id`, `recoveryID` le donne. Passkey : `AccountAuth { key, Webauthn }`.
    func signature(approvers: Approvers, pocket: Bool, recoveryID: UInt32) throws -> SCValXDR {
        switch self {
        case .card(let signed):
            guard approvers.cards.contains(signed.card.publicKey) else { throw ChipError.cardNotAccepted(tapped: signed.card.publicKey) }
            guard signed.signatures.count == 1, let signature = signed.signatures.first else {
                throw ChipError.malformedResponse("expected 1 signature, got \(signed.signatures.count)")
            }
            let chipAuth: SCValXDR = switch (signed.card.curve, signature) {
            case (.secp256k1, .secp256k1(let bytes)): try ChipAuthEncoding.chipAuthSecp256k1(signature: bytes, recoveryID: recoveryID)
            case (.p256, .p256(let bytes, let rndB)): try ChipAuthEncoding.chipAuthSecp256r1(signature: bytes, rndB: rndB)
            default: throw ChipError.malformedResponse("the signature doesn't match the card's curve")
            }
            return pocket ? chipAuth : ChipAuthEncoding.accountAuth(publicKey: signed.card.publicKey, chipAuth: chipAuth)
        case .passkey(let signed):
            guard !pocket, approvers.passkeys.contains(where: { $0.publicKey == signed.key }) else {
                throw PasskeyError.invalid("that passkey can't approve this")
            }
            return try ChipAuthEncoding.passkeyAccountAuth(
                publicKey: signed.key, authenticatorData: signed.assertion.authenticatorData,
                clientDataJSON: signed.assertion.clientDataJSON, signature: signed.assertion.signature
            )
        }
    }

    /// Une carte secp256k1 : le `recovery_id` est à chercher par simulation.
    var needsRecoveryID: Bool {
        if case .card(let signed) = self, signed.card.curve == .secp256k1 { return true }
        return false
    }

    /// Qui a signé, pour « Signed by … » : le nom local de la carte, ou « your passkey ».
    func name(cards: (ChipPublicKey) -> String) -> String {
        switch self {
        case .card(let signed): cards(signed.card.publicKey)
        case .passkey: Self.passkeyName
        }
    }

    /// « Signed by your passkey » : une passkey n'a pas de nom local.
    static let passkeyName = String(localized: "your passkey")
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
    static func sign(digest: Data, approvers: Approvers, authenticator: any PasskeyAuthenticator) async throws(PasskeyError) -> Approval {
        guard !approvers.passkeys.isEmpty else { throw PasskeyError.invalid("this account has no passkey for this app") }
        let assertion = try await authenticator.assertion(challenge: digest, allowedCredentialIDs: approvers.passkeys.map(\.credentialID))
        guard let signer = approvers.passkeys.first(where: { $0.credentialID == assertion.credentialID }) else {
            throw PasskeyError.invalid("a different passkey answered than the ones requested")
        }
        return .passkey(PasskeySignature(key: signer.publicKey, assertion: assertion))
    }
}
