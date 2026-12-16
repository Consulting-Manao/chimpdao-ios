import Foundation
import stellarsdk

/// Se connecter à un compte avec la seule passkey, sans carte et sans rien savoir d'avance
/// (CLIENT-INTEGRATION §5.9, « Signing in (discoverable) »).
///
/// Le principe tient en une phrase : **rien de local ne fait foi, la chaîne décide**. De la réponse
/// de l'authentificateur on garde le `credential_id`, la poignée et la sortie PRF, qui ne servent qu'à
/// savoir *quel compte interroger*. C'est `passkeys()` sur ce
/// compte qui dit si la passkey y est listée. Un fichier local, lui, n'est qu'un indice.
///
/// Sans liste de passkeys autorisées, le système propose toutes celles qu'il a pour `chimpdao.xyz` :
/// c'est le seul endroit où une liste vide est correcte, puisque justement on ne sait pas encore
/// quel compte la personne veut ouvrir.
enum PasskeySignInError: Error, Equatable, LocalizedError {
    /// La poignée ne fait ni 32 ni 64 octets : cette passkey n'a pas été faite par cette app.
    case notOurPasskey
    /// La poignée ne nomme pas une adresse de contrat lisible.
    case handleNamesNoAccount
    /// Le compte n'existe pas ou ne liste pas cette passkey, et son compte de frais ne tient rien : une création ou un
    /// ajout interrompu, à finir depuis sa note (§5.9, point 4), ou une passkey retirée.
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

/// Ce qu'une connexion apprend : le compte que la passkey ouvre, ou, quand elle n'en ouvre aucun, son compte de frais
/// qui tient encore des XLM.
enum PasskeySignInOutcome {
    case signedIn(PasskeySignInResult)
    /// Une création ou un ajout jamais fini (le téléphone a perdu sa note), ou une passkey retirée sans que son compte
    /// de frais soit passé à une autre. La passkey n'ouvrira plus ce compte (une assertion ne rend pas sa clé
    /// publique) : on rend ses XLM (`SorobanClient.mergeFeeAccount`). La clé reste en mémoire, jamais au trousseau :
    /// elle y remplacerait celle qui paie pour `account` sur ce téléphone.
    case strandedFees(account: String, credential: Data, fee: FeeAccount, balance: Int64)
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
///
/// La même feuille rend la sortie PRF : le compte de frais de cette passkey est gardé pour ce compte, et c'est lui
/// qui nomme le compte quand la poignée ne porte que le sel (une naissance d'après les comptes de frais).
@MainActor
struct PasskeySignIn {
    let accounts: ChimpAccountClient
    let client: SorobanClient
    let config: ChimpNetworkConfig
    let authenticator: any PasskeyAuthenticator

    func run() async throws -> PasskeySignInOutcome {
        // 1. Un défi au hasard : il n'est lié à aucune transaction, il ne sert qu'à faire parler
        //    l'authentificateur. Aucune liste de passkeys autorisées, pour qu'il les propose toutes.
        let assertion = try await authenticator.assertion(
            challenge: PasskeyAccountBirth.randomSalt(), allowedCredentialIDs: [], prf: FeeKey.prfInput
        )
        let fee = try assertion.prfOutput.map { try FeeKey.keyPair(seed: FeeKey.seed(prf: $0)) }

        // 2 et 3. La poignée, puis le compte qu'elle nomme.
        let account = try Self.account(ofUserHandle: assertion.userHandle, feeAccount: fee?.accountId, network: client.network)

        // 4. La chaîne tranche.
        let listed = try await client.isDeployed(account) ? try await accounts.passkeys(account: account, source: try config.readAccount()) : []
        guard let signer = listed.first(where: { $0.credentialID == assertion.credentialID }) else {
            // Un compte de frais qui ne tient que sa réserve ne peut rien rendre : il ne paierait pas sa fusion.
            if let fee, let state = try await client.feeAccountState(fee.accountId), state.canPay {
                return .strandedFees(
                    account: account, credential: assertion.credentialID, fee: FeeAccount(keyPair: fee, network: config.network), balance: state.balance
                )
            }
            throw PasskeySignInError.notOnThatAccount(account: account)
        }
        let fees = FeeAccounts(config: config, authenticator: authenticator)
        // Un compte de frais déjà connu ici reste celui qui paie : celui d'une autre passkey serait vide.
        if let prf = assertion.prfOutput, fees.known(for: account) == nil {
            _ = try fees.remember(prf: prf, credential: assertion.credentialID, for: account)
        }
        return .signedIn(PasskeySignInResult(account: account, signer: signer, passkeys: listed))
    }

    /// La partie pure de §5.9 : le compte qu'une poignée nomme. 64 octets : `salt ‖ compte`, le compte est écrit.
    /// 32 octets : le sel seul, le compte est celui que le compte de frais de la passkey a déployé avec ce sel.
    static func account(ofUserHandle handle: Data?, feeAccount: String?, network: Network) throws -> String {
        switch handle?.count {
        case PasskeyWebAuthn.userHandleBytes:
            guard let handle, let account = try? PasskeyWebAuthn.account(ofUserHandle: handle) else {
                throw PasskeySignInError.handleNamesNoAccount
            }
            return account
        case 32:
            guard let handle, let feeAccount else { throw FeeAccountError.noPRF }
            return try ChimpAccountClient.predictedAddress(deployer: feeAccount, salt: handle, network: network)
        default:
            throw PasskeySignInError.notOurPasskey
        }
    }
}

/// La barrière réseau de la création par passkey.
///
/// Un compte à passkey ne peut naître que sur un code que la flotte publie (§5.8). Là où elle ne
/// publie aucune tête de compte, il n'y a rien à proposer : le lien reste caché, plutôt que montré
/// puis refusé.
enum PasskeyAvailability {
    /// La flotte publie-t-elle un code de compte sur lequel faire naître ? La vraie barrière.
    static func canCreate(fleet: Fleet) -> Bool {
        (try? PasskeyAccountBirth.birthWasmHash(fleet: fleet)) != nil
    }
}
