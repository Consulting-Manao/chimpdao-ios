import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

/// L'implémentation réelle : la feuille passkey du système, par `AuthenticationServices`.
///
/// Le `relyingPartyIdentifier` est **toujours** ``PasskeyWebAuthn/relyingPartyID``, dans toutes les
/// configurations. Une passkey est liée à son domaine à vie : une variante par build fabriquerait des
/// passkeys définitivement inutilisables. iOS n'accepte ce domaine que si
/// `com.apple.developer.associated-domains` le déclare **et** que le site publie
/// `/.well-known/apple-app-site-association` ; sinon la feuille ne s'ouvre jamais.
///
/// Les réponses sont vérifiées ici, avant de rendre la main : §5.5 pour l'assertion, et pour la
/// création le `rp_id_hash` et la concordance du `credential_id` entre l'attestation et ce qu'iOS
/// annonce. Une réponse que le contrat refuserait devient une erreur avec une raison, au lieu d'une
/// transaction qui « trappe ».
@MainActor
final class SystemPasskeyAuthenticator: NSObject, PasskeyAuthenticator {
    private let relyingPartyID: String
    /// Borne de la feuille (§11 : 60 s). Au-delà, la demande est annulée et l'erreur est `timeout`.
    private let promptTimeout: Duration

    private var pending: Pending?
    private var timeoutTask: Task<Void, Never>?
    private var controller: ASAuthorizationController?

    nonisolated init(relyingPartyID: String = PasskeyWebAuthn.relyingPartyID, promptTimeout: Duration = .seconds(60)) {
        self.relyingPartyID = relyingPartyID
        self.promptTimeout = promptTimeout
    }

    private enum Pending {
        case registration(CheckedContinuation<Result<PasskeyAttestation.Registration, PasskeyError>, Never>)
        case assertion(
            CheckedContinuation<Result<PasskeyAssertion, PasskeyError>, Never>,
            challenge: Data,
            allowed: [Data],
            onlyHere: Bool
        )
    }

    // MARK: Création

    func createPasskey(userHandle: Data, displayName: String) async throws(PasskeyError) -> PasskeyAttestation.Registration {
        guard PasskeyWebAuthn.handleLengths.contains(userHandle.count) else {
            throw .invalid("user handle must be 32 or 64 bytes, got \(userHandle.count)")
        }
        guard pending == nil else { throw .invalid("another passkey prompt is already open") }

        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingPartyID)
        // Le défi de la création n'est pas vérifié par la chaîne (§5.2) : il est tiré au hasard pour
        // respecter WebAuthn, et rien de plus.
        let request = provider.createCredentialRegistrationRequest(
            challenge: Self.randomChallenge(),
            name: displayName,
            userID: userHandle
        )
        request.userVerificationPreference = .required
        // La sortie PRF dès la création : elle donne le compte de frais sans seconde feuille, quand l'authentificateur
        // la rend à ce moment-là (sinon, une assertion la donnera).
        request.prf = .inputValues(.saltInput1(FeeKey.prfInput))

        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<PasskeyAttestation.Registration, PasskeyError>, Never>) in
            pending = .registration(continuation)
            perform(request, onlyHere: false)
        }
        switch result {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }

    // MARK: Signature

    func assertion(challenge: Data, allowedCredentialIDs: [Data], prf: Data?, onlyHere: Bool) async throws(PasskeyError) -> PasskeyAssertion {
        guard challenge.count == 32 else {
            throw .invalid("the payload to sign must be 32 bytes, got \(challenge.count)")
        }
        guard pending == nil else { throw .invalid("another passkey prompt is already open") }

        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingPartyID)
        // Le défi **est** le paiement de 32 octets, tel quel : le système l'encode lui-même en
        // base64url dans le `clientDataJSON`. Rien n'est haché par-dessus (§12).
        let request = provider.createCredentialAssertionRequest(challenge: challenge)
        request.userVerificationPreference = .required
        request.allowedCredentials = allowedCredentialIDs.map {
            ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0)
        }
        if let prf { request.prf = .inputValues(.saltInput1(prf)) }

        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<PasskeyAssertion, PasskeyError>, Never>) in
            pending = .assertion(continuation, challenge: challenge, allowed: allowedCredentialIDs, onlyHere: onlyHere)
            perform(request, onlyHere: onlyHere)
        }
        switch result {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }

    // MARK: Conduite de la feuille

    private func perform(_ request: ASAuthorizationRequest, onlyHere: Bool) {
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        self.controller = controller
        timeoutTask = Task { [weak self, promptTimeout] in
            try? await Task.sleep(for: promptTimeout)
            guard !Task.isCancelled else { return }
            self?.timedOut()
        }
        // Sans passkey permise sur ce téléphone, iOS échoue alors aussitôt, sans rien montrer (`fault(for:onlyHere:)`).
        if onlyHere { controller.performRequests(options: .preferImmediatelyAvailableCredentials) } else { controller.performRequests() }
    }

    private func timedOut() {
        controller?.cancel()
        fail(PasskeyError(fault: .timeout, reason: "the passkey prompt timed out"))
    }

    /// Rend la main une seule fois, quoi qu'il arrive, et range tout.
    private func finish(registration result: Result<PasskeyAttestation.Registration, PasskeyError>) {
        guard case .registration(let continuation)? = pending else { return }
        cleanUp()
        continuation.resume(returning: result)
    }

    private func finish(assertion result: Result<PasskeyAssertion, PasskeyError>) {
        guard case .assertion(let continuation, _, _, _)? = pending else { return }
        cleanUp()
        continuation.resume(returning: result)
    }

    /// Une erreur, quelle que soit la demande en cours.
    private func fail(_ error: PasskeyError) {
        switch pending {
        case .registration: finish(registration: .failure(error))
        case .assertion: finish(assertion: .failure(error))
        case nil: break
        }
    }

    private func cleanUp() {
        pending = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        controller = nil
    }

    private static func randomChallenge() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }
}

// MARK: - Réponses du système

extension SystemPasskeyAuthenticator: ASAuthorizationControllerDelegate {
    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        switch pending {
        case .registration:
            finish(registration: registration(from: authorization.credential))
        case .assertion(_, let challenge, let allowed, _):
            finish(assertion: assertion(from: authorization.credential, challenge: challenge, allowed: allowed))
        case nil:
            break
        }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        let onlyHere = if case .assertion(_, _, _, true)? = pending { true } else { false }
        fail(Self.fault(for: error, onlyHere: onlyHere))
    }

    /// Une création : la clé est dans l'objet d'attestation, iOS ne l'expose pas autrement.
    private func registration(from credential: ASAuthorizationCredential) -> Result<PasskeyAttestation.Registration, PasskeyError> {
        guard let credential = credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration else {
            return .failure(.invalid("the system did not return a passkey registration"))
        }
        guard let attestation = credential.rawAttestationObject else {
            return .failure(.invalid("the new passkey came back without its attestation, so without its public key"))
        }
        do {
            var registration = try PasskeyAttestation.registration(fromAttestationObject: attestation)
            registration.prfOutput = credential.prf?.first.map(Self.bytes)
            guard registration.relyingPartyIDHash == PasskeyWebAuthn.relyingPartyIDHash(relyingPartyID) else {
                return .failure(.invalid("the new passkey belongs to a different site"))
            }
            guard registration.credentialID == credential.credentialID else {
                return .failure(.invalid("the attestation names a different credential than the system does"))
            }
            return .success(registration)
        } catch {
            return .failure(error)
        }
    }

    /// Une signature : les quatre contrôles de §5.5, puis DER → `r ‖ s` low-S.
    private func assertion(
        from credential: ASAuthorizationCredential,
        challenge: Data,
        allowed: [Data]
    ) -> Result<PasskeyAssertion, PasskeyError> {
        guard let credential = credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
            return .failure(.invalid("the system did not return a passkey assertion"))
        }
        do {
            try PasskeyWebAuthn.checkCredentialID(credential.credentialID, allowed: allowed)
            try PasskeyWebAuthn.checkAssertion(
                authenticatorData: credential.rawAuthenticatorData,
                clientDataJSON: credential.rawClientDataJSON,
                challenge: challenge,
                relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash(relyingPartyID)
            )
            let signature = try PasskeyWebAuthn.lowSSignature(fromDER: credential.signature)
            return .success(PasskeyAssertion(
                credentialID: credential.credentialID,
                authenticatorData: credential.rawAuthenticatorData,
                clientDataJSON: credential.rawClientDataJSON,
                signature: signature,
                userHandle: credential.userID.isEmpty ? nil : credential.userID,
                prfOutput: credential.prf.map { Self.bytes($0.first) }
            ))
        } catch {
            return .failure(error)
        }
    }

    private static func bytes(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    /// Les erreurs d'`AuthenticationServices`, nommées (§10 « Client-side faults »). Avec `onlyHere`
    /// (`preferImmediatelyAvailableCredentials`), « rien sur ce téléphone » revient en `.canceled` ou en `.notInteractive`
    /// (lequel, selon la version d'iOS : à confirmer sur l'appareil), et une feuille fermée en `.canceled` : tous sont `.notHere`.
    static func fault(for error: any Error, onlyHere: Bool = false) -> PasskeyError {
        guard let error = error as? ASAuthorizationError else {
            return .invalid("the passkey prompt failed: \(error.localizedDescription)")
        }
        switch error.code {
        case .canceled where onlyHere, .notInteractive where onlyHere:
            return PasskeyError(fault: .notHere, reason: "no passkey of this account answered on this iPhone")
        case .canceled:
            return PasskeyError(fault: .cancelled, reason: "the passkey prompt was cancelled")
        case .notHandled, .notInteractive:
            return PasskeyError(fault: .unsupported, reason: "this iPhone cannot show the passkey prompt here")
        default:
            return .invalid("the passkey prompt failed: \(error.localizedDescription)")
        }
    }
}

extension SystemPasskeyAuthenticator: ASAuthorizationControllerPresentationContextProviding {
    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first ?? ASPresentationAnchor()
    }
}
