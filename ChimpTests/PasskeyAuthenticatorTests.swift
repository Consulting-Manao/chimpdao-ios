import AuthenticationServices
import Foundation
import Testing
@testable import ChimpDAO

/// Étape 2 : l'enveloppe autour d'`AuthenticationServices`.
///
/// La feuille du système ne s'ouvre pas dans un test, donc ce qui est vérifié ici est tout ce qui
/// l'entoure : les refus **avant** d'ouvrir la feuille, la traduction des erreurs d'iOS en fautes
/// nommées, et le contrat du protocole (la liste des passkeys autorisées est bien transmise).
/// La capture d'une vraie assertion est le rôle de G1, sur un iPhone.
@MainActor
struct PasskeyAuthenticatorTests {
    private var registration: PasskeyAttestation.Registration {
        PasskeyAttestation.Registration(
            publicKey: PasskeyCoreTests.key,
            credentialID: PasskeyCoreTests.credentialID,
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
    }

    private var assertion: PasskeyAssertion {
        PasskeyAssertion(
            credentialID: PasskeyCoreTests.credentialID,
            authenticatorData: PasskeyCoreTests.authenticatorData,
            clientDataJSON: PasskeyCoreTests.clientDataJSON,
            signature: PasskeyCoreTests.signature,
            userHandle: Data(repeating: 0x5a, count: 64)
        )
    }

    // MARK: Refus avant d'ouvrir la feuille

    /// Un paiement qui ne fait pas 32 octets est refusé sans déranger la personne.
    @Test func anAssertionOfTheWrongChallengeLengthIsRefusedWithoutAPrompt() async {
        let authenticator = SystemPasskeyAuthenticator()
        await #expect(throws: PasskeyError.self) {
            try await authenticator.assertion(challenge: Data(repeating: 0xab, count: 31), allowedCredentialIDs: [])
        }
    }

    /// Une poignée qui ne fait pas 64 octets ne doit jamais créer de passkey : elle serait inutilisable
    /// pour toujours, puisque la connexion lit le compte dans `userHandle[32..64]`.
    @Test func aCreationWithTheWrongHandleLengthIsRefusedWithoutAPrompt() async {
        let authenticator = SystemPasskeyAuthenticator()
        await #expect(throws: PasskeyError.self) {
            try await authenticator.createPasskey(userHandle: Data(repeating: 0x5a, count: 63), displayName: "Chimp Main account")
        }
    }

    // MARK: Les erreurs d'iOS, traduites

    @Test func aCancelledPromptIsNamedCancelled() {
        let error = ASAuthorizationError(.canceled)
        #expect(SystemPasskeyAuthenticator.fault(for: error).fault == .cancelled)
    }

    @Test func aPromptThatCannotBeShownIsNamedUnsupported() {
        #expect(SystemPasskeyAuthenticator.fault(for: ASAuthorizationError(.notHandled)).fault == .unsupported)
        #expect(SystemPasskeyAuthenticator.fault(for: ASAuthorizationError(.notInteractive)).fault == .unsupported)
    }

    /// Demandée pour ce téléphone seul, « aucune passkey ici » revient en `.canceled` ou en `.notInteractive` selon la
    /// version d'iOS : les deux mènent à la création d'une passkey ici, jamais à « this iPhone can't use a passkey ».
    @Test func nothingOnThisPhoneIsNamedNotHere() {
        #expect(SystemPasskeyAuthenticator.fault(for: ASAuthorizationError(.canceled), onlyHere: true).fault == .notHere)
        #expect(SystemPasskeyAuthenticator.fault(for: ASAuthorizationError(.notInteractive), onlyHere: true).fault == .notHere)
        #expect(SystemPasskeyAuthenticator.fault(for: ASAuthorizationError(.notHandled), onlyHere: true).fault == .unsupported)
    }

    @Test func anyOtherFailureIsNamedInvalid() {
        #expect(SystemPasskeyAuthenticator.fault(for: ASAuthorizationError(.failed)).fault == .invalid)
        #expect(SystemPasskeyAuthenticator.fault(for: ASAuthorizationError(.invalidResponse)).fault == .invalid)
        let other = NSError(domain: "whatever", code: 1)
        #expect(SystemPasskeyAuthenticator.fault(for: other).fault == .invalid)
    }

    // MARK: Le contrat du protocole

    /// L'appelant doit transmettre les `credential_id` que la chaîne liste : sans eux, le système peut
    /// proposer la passkey d'un autre compte Chimp du même téléphone, que le contrat rejette (`#507`)
    /// seulement après Face ID et une transaction construite.
    @Test func theAllowedCredentialsAreHandedToTheAuthenticator() async throws {
        let authenticator = MockPasskeyAuthenticator(assertion: .success(assertion))
        let allowed = [PasskeyCoreTests.credentialID, Data(repeating: 0x44, count: 16)]
        _ = try await authenticator.assertion(challenge: PasskeyCoreTests.payload, allowedCredentialIDs: allowed)
        #expect(authenticator.lastAllowedCredentialIDs == allowed)
        #expect(authenticator.lastChallenge == PasskeyCoreTests.payload)
        #expect(authenticator.assertedCount == 1)
    }

    /// Le faux applique la même règle sur la poignée que la vraie implémentation : un test ne peut pas
    /// créer une passkey que l'app refuserait.
    @Test func theMockRefusesAHandleOfTheWrongLength() async {
        let authenticator = MockPasskeyAuthenticator(registration: .success(registration))
        await #expect(throws: PasskeyError.self) {
            try await authenticator.createPasskey(userHandle: Data(repeating: 0x5a, count: 31), displayName: "x")
        }
    }

    @Test func theMockReturnsThePreparedRegistration() async throws {
        let authenticator = MockPasskeyAuthenticator(registration: .success(registration))
        let handle = Data(repeating: 0x5a, count: 64)
        let created = try await authenticator.createPasskey(userHandle: handle, displayName: "Chimp Main account")
        #expect(created.publicKey == PasskeyCoreTests.key)
        #expect(authenticator.lastUserHandle == handle)
    }

    /// Une assertion rendue par le faux porte bien une signature déjà en low-S et une poignée de
    /// 64 octets : c'est la forme que le reste de l'app attend.
    @Test func thePreparedAssertionHasTheShapeTheChainNeeds() async throws {
        let authenticator = MockPasskeyAuthenticator(assertion: .success(assertion))
        let signed = try await authenticator.assertion(challenge: PasskeyCoreTests.payload, allowedCredentialIDs: [])
        #expect(signed.signature.count == 64)
        #expect(signed.signature == PasskeyCoreTests.signature)
        #expect(signed.userHandle?.count == PasskeyWebAuthn.userHandleBytes)
        try PasskeyWebAuthn.checkAssertion(
            authenticatorData: signed.authenticatorData,
            clientDataJSON: signed.clientDataJSON,
            challenge: PasskeyCoreTests.payload,
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
    }

    /// Le domaine est le même dans toutes les configurations : une passkey est liée au sien à vie.
    @Test func theRelyingPartyIsAlwaysTheProductionDomain() {
        #expect(PasskeyWebAuthn.relyingPartyID == "chimpdao.xyz")
    }
}
