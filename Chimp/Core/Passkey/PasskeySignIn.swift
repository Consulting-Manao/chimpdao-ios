import Foundation
import stellarsdk

/// Se connecter à un compte avec la seule passkey, sans carte et sans rien savoir d'avance
/// (CLIENT-INTEGRATION §5.9, « Signing in (discoverable) »).
///
/// Le principe tient en une phrase : **rien de local ne fait foi, la chaîne décide**. De la réponse
/// de l'authentificateur on ne garde que deux choses — le `credential_id` et la poignée de
/// 64 octets — et la poignée ne sert qu'à savoir *quel compte interroger*. C'est `passkeys()` sur ce
/// compte qui dit si la passkey y est listée. Un fichier local, lui, n'est qu'un indice.
///
/// Sans liste de passkeys autorisées, le système propose toutes celles qu'il a pour `chimpdao.xyz` :
/// c'est le seul endroit où une liste vide est correcte, puisque justement on ne sait pas encore
/// quel compte la personne veut ouvrir.
enum PasskeySignInError: Error, Equatable, LocalizedError {
    /// La poignée ne fait pas 64 octets : cette passkey n'a pas été faite par cette app.
    case notOurPasskey
    /// La poignée ne nomme pas une adresse de contrat lisible.
    case handleNamesNoAccount
    /// Le compte existe mais ne liste pas cette passkey. Seule raison légitime : une création
    /// interrompue, qu'il faut finir depuis sa note (§5.9, point 4).
    case notOnThatAccount(account: String)

    var errorDescription: String? {
        switch self {
        case .notOurPasskey:
            "This passkey was not made by ChimpDAO."
        case .handleNamesNoAccount:
            "This passkey does not name a ChimpDAO account."
        case .notOnThatAccount(let account):
            "That passkey is not on this account (\(account))."
        }
    }
}

/// Ce qu'une connexion réussie apprend.
struct PasskeySignInResult: Equatable, Sendable {
    let account: String
    /// La passkey telle que **la chaîne** la liste, pas telle que le téléphone la croyait.
    let signer: PasskeySigner
    /// Toutes les passkeys du compte, pour les garder en indice et pour signer ensuite.
    let passkeys: [PasskeySigner]
}

/// Connexion découvrable : la personne choisit sa passkey, l'app en déduit le compte et le vérifie.
@MainActor
struct PasskeySignIn {
    let accounts: ChimpAccountClient
    let client: SorobanClient
    let config: ChimpNetworkConfig
    let authenticator: any PasskeyAuthenticator

    func run() async throws -> PasskeySignInResult {
        // 1. Un défi au hasard : il n'est lié à aucune transaction, il ne sert qu'à faire parler
        //    l'authentificateur. Aucune liste de passkeys autorisées, pour qu'il les propose toutes.
        var challenge = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, challenge.count, &challenge)
        let assertion = try await authenticator.assertion(challenge: Data(challenge), allowedCredentialIDs: [])

        // 2 et 3. La poignée, puis le compte qu'elle nomme.
        let account = try Self.account(ofUserHandle: assertion.userHandle)

        // 4. La chaîne tranche.
        let source = try await client.account(config.feePayer)
        let listed = try await accounts.passkeys(account: account, source: source)
        guard let signer = listed.first(where: { $0.credentialID == assertion.credentialID }) else {
            throw PasskeySignInError.notOnThatAccount(account: account)
        }
        return PasskeySignInResult(account: account, signer: signer, passkeys: listed)
    }

    /// La partie pure de §5.9 : une poignée de 64 octets, et le compte qu'elle nomme.
    static func account(ofUserHandle handle: Data?) throws(PasskeySignInError) -> String {
        guard let handle, handle.count == PasskeyWebAuthn.userHandleBytes else {
            throw .notOurPasskey
        }
        guard let account = try? PasskeyWebAuthn.account(ofUserHandle: handle) else {
            throw .handleNamesNoAccount
        }
        return account
    }
}

/// La barrière réseau de la création par passkey.
///
/// Un compte à passkey ne peut naître que sur un code que la flotte publie (§5.8). Là où elle ne
/// publie aucune tête de compte — le mainnet aujourd'hui, dont la configuration n'a même pas de hash
/// de compte —, il n'y a rien à proposer : le lien reste caché, plutôt que montré puis refusé.
enum PasskeyAvailability {
    /// La configuration permet-elle **d'envisager** les passkeys sur ce réseau ? Lecture locale, sans
    /// réseau : elle sert à ne pas même tenter la lecture de la flotte là où il n'y a rien.
    static func isConfigured(_ config: ChimpNetworkConfig) -> Bool {
        !config.contracts.factory.isEmpty && !config.contracts.accountWasmHash.isEmpty
    }

    /// La flotte publie-t-elle un code de compte sur lequel faire naître ? La vraie barrière.
    static func canCreate(fleet: Fleet) -> Bool {
        (try? PasskeyAccountBirth.birthWasmHash(fleet: fleet)) != nil
    }
}
