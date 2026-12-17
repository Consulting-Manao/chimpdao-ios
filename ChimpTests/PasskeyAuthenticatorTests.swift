import AuthenticationServices
import Foundation
import Testing
@testable import ChimpDAO

/// L'enveloppe autour d'`AuthenticationServices`. La feuille du système ne s'ouvre pas dans un test : ce qui est
/// vérifié ici est ce qui l'entoure, les refus **avant** d'ouvrir la feuille et la traduction des erreurs d'iOS en
/// fautes nommées, d'où l'app décide de la suite. La capture d'une vraie assertion est le rôle de G1, sur un iPhone.
@MainActor
struct PasskeyAuthenticatorTests {
    /// Un paiement qui ne fait pas 32 octets est refusé sans déranger la personne ; une poignée qui ne fait pas 64
    /// octets ne crée jamais de passkey : elle serait inutilisable pour toujours, la connexion lit le compte dans
    /// `userHandle[32..64]`.
    @Test("Défi de la mauvaise taille, poignée de la mauvaise taille : refusés sans ouvrir la feuille")
    func refusedWithoutAPrompt() async {
        let authenticator = SystemPasskeyAuthenticator()
        await #expect(throws: PasskeyError.self) {
            try await authenticator.assertion(challenge: Data(repeating: 0xab, count: 31), allowedCredentialIDs: [])
        }
        await #expect(throws: PasskeyError.self) {
            try await authenticator.createPasskey(userHandle: Data(repeating: 0x5a, count: 63), displayName: "Chimp Main account")
        }
    }

    /// Demandée pour ce téléphone seul, « aucune passkey ici » revient en `.canceled` ou en `.notInteractive` selon la
    /// version d'iOS : les deux mènent à la création d'une passkey ici, jamais à « this iPhone can't use a passkey ».
    @Test("Erreurs d'iOS : annulée, impossible à montrer, rien sur ce téléphone, tout le reste invalide")
    func iosErrorsAreNamed() {
        let named = { (error: Error, onlyHere: Bool) in SystemPasskeyAuthenticator.fault(for: error, onlyHere: onlyHere).fault }
        #expect(named(ASAuthorizationError(.canceled), false) == .cancelled)
        #expect(named(ASAuthorizationError(.notHandled), false) == .unsupported)
        #expect(named(ASAuthorizationError(.notInteractive), false) == .unsupported)
        #expect(named(ASAuthorizationError(.canceled), true) == .notHere)
        #expect(named(ASAuthorizationError(.notInteractive), true) == .notHere)
        #expect(named(ASAuthorizationError(.notHandled), true) == .unsupported)
        #expect(named(ASAuthorizationError(.failed), false) == .invalid)
        #expect(named(ASAuthorizationError(.invalidResponse), false) == .invalid)
        #expect(named(NSError(domain: "whatever", code: 1), false) == .invalid)
    }
}
