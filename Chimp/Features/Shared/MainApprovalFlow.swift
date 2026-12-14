import Foundation

/// Les étapes d'approbation communes aux enums d'étapes d'Envoyer, Swap et Grow (leurs cas les satisfont).
protocol ApprovalStages: Equatable {
    static var preparing: Self { get }
    static var choosingApprover: Self { get }
}

/// Envoyer, Swap et Grow : une carte ou une passkey du Main approuve ce que la vérification a montré, en pairs
/// (CLIENT-INTEGRATION §5.11). Le parcours garde ses étapes et sa carte (PIN, tap) ; cette extension décide qui approuve
/// et mène la passkey, une seule fois pour les trois.
protocol MainApprovalFlow: AnyObject {
    associatedtype Stage: ApprovalStages
    associatedtype Signed

    var approvalStage: Stage { get set }
    /// Une passkey approuve : choisie, ou le Main n'a que des passkeys.
    var approvesWithPasskey: Bool { get set }
    var isPrepared: Bool { get }
    var signingSteps: [SigningStep] { get }
    /// La carte : le PIN ou le tap, selon l'ordre choisi.
    func beginSigning()
    /// L'autorisation refaite si elle arrive à expiration, puis la feuille des passkeys.
    func passkeySignature() async throws -> Signed
    func send(_ signed: Signed) async
    /// Rien n'est parti : retour à la vérification, la raison dite (rien si la feuille des passkeys a été fermée).
    func approvalFailed(_ error: Error) async
}

extension MainApprovalFlow {
    /// « Looks good », la préparation lancée : le choix si le Main a les deux sortes ; une carte (son PIN tout de suite
    /// s'il vient d'abord) ; ou la passkey, une fois prêt.
    func startApproval(_ route: ApprovalRoute) {
        approvesWithPasskey = route == .passkey
        switch route {
        case .choice: approvalStage = .choosingApprover
        case .card where signingSteps.first == .pin: beginSigning()
        case .card, .passkey: approvalStage = .preparing
        }
    }

    /// La préparation a abouti : ce qui attendait reprend.
    func preparationDone() {
        guard approvalStage == .preparing else { return }
        approvesWithPasskey ? approveWithPasskey() : beginSigning()
    }

    /// « A card » : la suite habituelle (PIN, tap), la préparation continue derrière.
    func chooseCard() {
        guard approvalStage == .choosingApprover else { return }
        if isPrepared || signingSteps.first == .pin { beginSigning() } else { approvalStage = .preparing }
    }

    /// « A passkey » : la feuille du système dès que c'est prêt.
    func choosePasskey() {
        guard approvalStage == .choosingApprover else { return }
        approvesWithPasskey = true
        if isPrepared { approveWithPasskey() } else { approvalStage = .preparing }
    }

    private func approveWithPasskey() {
        approvalStage = .preparing
        Task {
            do {
                await send(try await passkeySignature())
            } catch {
                await approvalFailed(error)
            }
        }
    }
}

@MainActor
extension PasskeyError {
    /// La personne a fermé la feuille : rien à dire, rien n'est parti.
    static func wasClosed(_ error: Error) -> Bool { (error as? PasskeyError)?.fault == .cancelled }

    /// Ce que l'écran dit quand une passkey n'a pas approuvé.
    var approvalMessage: String { PasskeyChangeModel.message(for: self, signing: true) }
}
