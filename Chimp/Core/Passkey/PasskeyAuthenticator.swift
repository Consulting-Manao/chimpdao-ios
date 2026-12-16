import Foundation

/// Ce qu'une assertion de passkey rapporte, déjà vérifiée et normalisée : les quatre contrôles de
/// CLIENT-INTEGRATION §5.5 sont passés et la signature est en `r ‖ s` low-S.
struct PasskeyAssertion: Equatable, Sendable {
    let credentialID: Data
    let authenticatorData: Data
    let clientDataJSON: Data
    /// `r ‖ s` brut, déjà normalisé en low-S (§5.6).
    let signature: Data
    /// La poignée (32 ou 64 octets), quand l'authentificateur la rend. Indispensable à la connexion
    /// « découvrable » (§5.9), où c'est elle qui nomme le compte.
    let userHandle: Data?
    /// La sortie PRF demandée (`FeeKey.prfInput`), sinon `nil`. Secret racine du compte de frais : jamais écrite,
    /// jamais affichée.
    var prfOutput: Data? = nil
}

/// Créer une passkey, et lui faire signer un paiement de 32 octets.
///
/// `SystemPasskeyAuthenticator` dans l'app, ``MockPasskeyAuthenticator`` dans les tests et sur le
/// simulateur — comme chaque service de `Core/`, pour que l'interface tourne sans vraie passkey.
///
/// Deux choses que ce protocole **ne fait pas**, exprès :
///
/// - Il ne choisit pas la passkey. L'appelant passe les `credential_id` que la **chaîne** liste pour
///   ce compte ; sans ça le système peut proposer la passkey d'un autre compte Chimp du même
///   téléphone, que le contrat rejetterait (`#507`) seulement après Face ID et une transaction
///   construite. Une liste vide n'est correcte qu'à la connexion découvrable (§5.9).
/// - Il ne touche pas au verrou de l'app. Une assertion passe par la feuille du système
///   (`AuthenticationServices`) ; le verrou, lui, est du `LocalAuthentication` et n'autorise rien.
///   Les confondre reviendrait à prendre un déverrouillage pour une signature.
@MainActor
protocol PasskeyAuthenticator: Sendable {
    /// Crée une passkey découvrable, vérifiée par l'utilisateur, sur `chimpdao.xyz`, et demande sa sortie PRF
    /// (`FeeKey.prfInput`). `userHandle` : le sel seul (32 octets) à la naissance, `salt ‖ compte` (64) pour une
    /// passkey ajoutée à un compte qui existe (§5.3).
    func createPasskey(userHandle: Data, displayName: String) async throws(PasskeyError) -> PasskeyAttestation.Registration

    /// Fait signer `challenge` (le paiement de 32 octets de §4) par une des passkeys autorisées, et rend la sortie PRF
    /// de `prf` si on la demande. `onlyHere` : seulement si l'une d'elles est sur ce téléphone, sinon `.notHere` tout de
    /// suite, sans feuille ; une feuille d'assertion ne propose jamais d'en créer une, seulement « un appareil proche ».
    func assertion(challenge: Data, allowedCredentialIDs: [Data], prf: Data?, onlyHere: Bool) async throws(PasskeyError) -> PasskeyAssertion
}

extension PasskeyAuthenticator {
    func assertion(challenge: Data, allowedCredentialIDs: [Data], prf: Data? = nil) async throws(PasskeyError) -> PasskeyAssertion {
        try await assertion(challenge: challenge, allowedCredentialIDs: allowedCredentialIDs, prf: prf, onlyHere: false)
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Faux authentificateur : rend ce qu'on lui a préparé, sans aucune feuille du système. Il applique
/// quand même les vérifications de l'appelant, pour qu'un test qui lui donne une réponse invalide
/// échoue comme le ferait la vraie implémentation.
@MainActor
final class MockPasskeyAuthenticator: PasskeyAuthenticator {
    var registration: Result<PasskeyAttestation.Registration, PasskeyError>
    var assertionResult: Result<PasskeyAssertion, PasskeyError>
    /// Ce que le dernier appel a demandé, pour qu'un test vérifie la liste des passkeys autorisées.
    private(set) var lastChallenge: Data?
    private(set) var lastAllowedCredentialIDs: [Data] = []
    private(set) var lastUserHandle: Data?
    private(set) var createdCount = 0
    private(set) var assertedCount = 0

    init(
        registration: Result<PasskeyAttestation.Registration, PasskeyError> = .failure(.invalid("no registration prepared")),
        assertion: Result<PasskeyAssertion, PasskeyError> = .failure(.invalid("no assertion prepared"))
    ) {
        self.registration = registration
        self.assertionResult = assertion
    }

    func createPasskey(userHandle: Data, displayName: String) async throws(PasskeyError) -> PasskeyAttestation.Registration {
        createdCount += 1
        lastUserHandle = userHandle
        guard PasskeyWebAuthn.handleLengths.contains(userHandle.count) else {
            throw .invalid("user handle must be 32 or 64 bytes, got \(userHandle.count)")
        }
        switch registration {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }

    func assertion(challenge: Data, allowedCredentialIDs: [Data], prf: Data?, onlyHere: Bool) async throws(PasskeyError) -> PasskeyAssertion {
        assertedCount += 1
        lastChallenge = challenge
        lastAllowedCredentialIDs = allowedCredentialIDs
        switch assertionResult {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }
}
#endif
