import Foundation
import LocalAuthentication
import Observation

/// Ce que l'iPhone permet pour déverrouiller l'app.
enum DeviceLockKind: Equatable, Sendable {
    case faceID
    case touchID
    /// Pas de biométrie enregistrée, mais un code : l'iPhone demande son code.
    case passcode
    /// Pas de code sur l'iPhone : impossible de protéger l'app.
    case unavailable
}

/// Résultat d'une demande de Face ID (ou du code de l'iPhone).
enum DeviceAuthenticationResult: Equatable, Sendable {
    case success
    /// Fenêtre fermée par la personne, par une autre app ou par le système.
    case cancelled
    /// Plus de code sur l'iPhone : la protection n'est plus possible.
    case unavailable
    case failed(String)
}

/// Face ID, Touch ID ou code de l'iPhone. `LocalDeviceAuthenticator` dans l'app, un faux dans les tests. `context` : celui
/// qui, une fois évalué, ouvre aussi les graines des comptes de frais (`FeeKeyVault`) sans seconde fenêtre.
protocol DeviceAuthenticator: Sendable {
    func kind() -> DeviceLockKind
    /// Face ID (ou Touch ID), avec repli sur le code de l'iPhone.
    func authenticate(reason: String, context: LAContext) async -> DeviceAuthenticationResult
    /// **Directement** le code de l'iPhone, sans Face ID (« Use iPhone passcode »).
    func authenticateWithPasscode(reason: String, context: LAContext) async -> DeviceAuthenticationResult
}

/// `LocalAuthentication`. Rien n'est gardé : ni secret, ni résultat. Face ID exige `NSFaceIDUsageDescription`.
struct LocalDeviceAuthenticator: DeviceAuthenticator {
    func kind() -> DeviceLockKind {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return .unavailable }
        // `biometryType` n'est renseigné qu'après `canEvaluatePolicy`.
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
            switch context.biometryType {
            case .faceID: return .faceID
            case .touchID: return .touchID
            default: return .passcode
            }
        }
        return .passcode
    }

    /// Règle `.deviceOwnerAuthentication` : Face ID (ou Touch ID), puis le code de l'iPhone si Face ID échoue.
    func authenticate(reason: String, context: LAContext) async -> DeviceAuthenticationResult {
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) ? .success : .cancelled
        } catch {
            return Self.result(for: error)
        }
    }

    /// iOS n'a pas de règle « code seul » : `.deviceOwnerAuthentication` essaie toujours Face ID d'abord. Une simple
    /// évaluation d'un contrôle d'accès limité au code de l'iPhone (`.devicePasscode`) ouvre directement la saisie du code.
    /// Rien n'est écrit dans le trousseau : aucun élément n'est créé ni lu, seule la vérification a lieu.
    func authenticateWithPasscode(reason: String, context: LAContext) async -> DeviceAuthenticationResult {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .devicePasscode, &error
        ) else {
            return .failed(error.map { "\($0.takeRetainedValue())" } ?? "SecAccessControlCreateWithFlags")
        }
        do {
            return try await context.evaluateAccessControl(access, operation: .useItem, localizedReason: reason) ? .success : .cancelled
        } catch {
            return Self.result(for: error)
        }
    }

    private static func result(for error: Error) -> DeviceAuthenticationResult {
        guard let error = error as? LAError else { return .failed("\(error)") }
        switch error.code {
        case .userCancel, .appCancel, .systemCancel, .userFallback: return .cancelled
        case .passcodeNotSet: return .unavailable
        default: return .failed("\(error.code.rawValue): \(error.localizedDescription)")
        }
    }
}

/// Le verrou de l'app : **obligatoire** dès qu'un compte est ouvert (décision du 2026-12-16), parce qu'il ouvre aussi la
/// graine du compte de frais, scellée par la Secure Enclave (`FeeKeyStore`). Un seul Face ID à l'ouverture, puis aucune
/// demande pour une signature du compte de frais pendant la session.
/// - Aucun verrou sans compte ouvert (A1, onboarding, après la déconnexion du dernier compte).
/// - Verrouillé au lancement et à chaque **retour d'arrière-plan** ; les graines ouvertes sont alors oubliées.
/// - Changer de compte, app ouverte, ne reverrouille pas : la personne vient de prouver qu'elle est là.
/// - Jamais sur un simple passage « inactif » : la feuille NFC d'iOS, la fenêtre Face ID elle-même, la feuille passkey et
///   le centre de contrôle rendent l'app inactive sans la quitter ; une signature en cours n'est jamais recouverte.
/// - Toujours deux moyens d'ouvrir : Face ID (avec repli sur le code) et « Use iPhone passcode » (le code, directement).
///   Pas de code propre à l'app.
/// - Sans code sur l'iPhone (donc sans Face ID), rien ne prouve qui ouvre l'app : elle reste verrouillée et le dit.
/// Le verrou recouvre l'écran ; il n'interrompt rien de ce qui tourne dessous.
@Observable
final class AppLock {
    private let session: AppSession
    private let authenticator: DeviceAuthenticator
    private let vault: FeeKeyVault

    /// L'écran de verrouillage recouvre l'app.
    private(set) var isLocked: Bool
    private(set) var isAuthenticating = false
    /// Face ID doit être proposé au prochain passage au premier plan (lancement, retour d'arrière-plan). Remis à faux
    /// dès qu'il est proposé : une fenêtre Face ID annulée ne revient pas en boucle (boutons à la place).
    private var promptsWhenActive: Bool
    /// Compte pour lequel l'état du verrou a été décidé (détecte un changement de compte).
    private var lockedAccount: String?
    /// Dernier échec technique (texte pour « Technical details »).
    private(set) var lastFailure: String?
    /// Le propriétaire de l'iPhone a donné Face ID ou son code depuis le dernier passage en arrière-plan, ici ou dans la
    /// session que celle-ci remplace (changement de réseau). « Pas verrouillée » ne le prouve pas : sans compte ouvert, rien
    /// n'a été demandé (revue de sécurité F-dc1bd94e66).
    private(set) var ownerVerified: Bool

    /// Chimp Admin (`CHIMP_ADMIN_APP`, décision de Barth du 2026-10-20) : verrouillée à **chaque ouverture**, avec ou
    /// sans compte (la clé admin testnet est dans le trousseau de ce téléphone).
    let alwaysLocked: Bool

    /// `previous` : le verrou de la session que celle-ci remplace (changement de réseau). L'app ouverte le reste, sans
    /// redemander Face ID, seulement si son propriétaire y a été vérifié.
    init(
        session: AppSession, authenticator: DeviceAuthenticator = LocalDeviceAuthenticator(), alwaysLocked: Bool = false,
        vault: FeeKeyVault = .shared, following previous: AppLock? = nil
    ) {
        self.session = session
        self.authenticator = authenticator
        self.alwaysLocked = alwaysLocked
        self.vault = vault
        let verified = previous?.ownerVerified ?? false
        ownerVerified = verified
        let locked = !verified && (alwaysLocked || session.wallet.account != nil)
        isLocked = locked
        promptsWhenActive = locked
        lockedAccount = session.wallet.account?.address
        vault.setLocked(locked)
    }

    /// Un compte est ouvert, ou Chimp Admin.
    var isEnabled: Bool { alwaysLocked || session.wallet.account != nil }

    /// Ce que l'iPhone permet (texte des boutons).
    var kind: DeviceLockKind { authenticator.kind() }

    /// Raison affichée par iOS pour Touch ID et le code (Face ID affiche `NSFaceIDUsageDescription`).
    static var reason: String { String(localized: "Unlock ChimpDAO") }

    // MARK: Cycle de vie

    /// L'app passe en arrière-plan : les graines ouvertes sont oubliées, et l'app se verrouille (l'aperçu du sélecteur
    /// d'apps ne montre plus les soldes).
    func didEnterBackground() {
        ownerVerified = false
        vault.close(locked: isEnabled)
        guard isEnabled else { return }
        isLocked = true
        promptsWhenActive = true
    }

    /// L'app est au premier plan : Face ID est proposé s'il vient d'un lancement ou d'un retour d'arrière-plan.
    func didBecomeActive() async {
        guard isLocked, promptsWhenActive else { return }
        promptsWhenActive = false
        await unlock()
    }

    /// Le compte affiché a changé (Switch account, « + Add an account », déconnexion, onboarding, « Erase everything ») :
    /// l'app ouverte le reste ; plus de compte, plus de verrou.
    func accountDidChange() async {
        let account = session.wallet.account?.address
        guard account != lockedAccount else { return }
        lockedAccount = account
        guard !alwaysLocked, !isEnabled else { return }
        lastFailure = nil
        isLocked = false
        promptsWhenActive = false
        vault.setLocked(false)
    }

    /// « Unlock with Face ID » : Face ID, avec repli sur le code de l'iPhone.
    func unlock() async {
        await open { await self.authenticator.authenticate(reason: Self.reason, context: $0) }
    }

    /// « Use iPhone passcode » : le code de l'iPhone, sans passer par Face ID.
    func unlockWithPasscode() async {
        await open { await self.authenticator.authenticateWithPasscode(reason: Self.reason, context: $0) }
    }

    private func open(_ ask: (LAContext) async -> DeviceAuthenticationResult) async {
        guard isLocked, !isAuthenticating else { return }
        guard isEnabled else {
            isLocked = false
            vault.setLocked(false)
            return
        }
        // Sans code sur l'iPhone, l'écran de verrouillage demande d'en mettre un.
        guard authenticator.kind() != .unavailable else { return }
        let (result, context) = await authenticate(ask)
        switch result {
        case .success:
            lastFailure = nil
            isLocked = false
            await vault.open(context: context)
        case .cancelled, .unavailable:
            lastFailure = nil
        case .failed(let detail):
            lastFailure = detail
        }
    }

    /// Face ID (avec repli sur le code), même sans compte ouvert : un compte qui s'ouvrirait sans tap de carte ne se montre
    /// qu'au propriétaire de l'iPhone (`CrossNetworkSignIn`). Demandé une fois jusqu'au prochain arrière-plan ; sans code
    /// sur l'iPhone, jamais vrai.
    func verifyOwner() async -> Bool {
        guard !ownerVerified else { return true }
        guard !isAuthenticating, authenticator.kind() != .unavailable else { return false }
        let (result, context) = await authenticate { await self.authenticator.authenticate(reason: Self.reason, context: $0) }
        guard result == .success else { return false }
        await vault.open(context: context)
        // Quittée pendant l'ouverture : ce Face ID ne vaut plus.
        return ownerVerified
    }

    /// Face ID ou le code, demandé maintenant : la seule façon dont le propriétaire devient vérifié. Le contexte réussi ouvre
    /// ensuite les graines ; l'appelant change son état avant, pour qu'un arrière-plan pendant l'ouverture ait le dernier mot.
    private func authenticate(_ ask: (LAContext) async -> DeviceAuthenticationResult) async -> (DeviceAuthenticationResult, LAContext) {
        isAuthenticating = true
        let context = LAContext()
        let result = await ask(context)
        isAuthenticating = false
        if result == .success { ownerVerified = true }
        return (result, context)
    }
}
