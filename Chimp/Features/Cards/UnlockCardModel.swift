import CoreNFC
import Foundation
import Observation

/// ViewModel de « Unlock this card » : une carte dont le PIN est bloqué (trop de PIN faux). Revue, code de déblocage
/// (le PUK), nouveau PIN (deux fois), puis **un tap** qui démarre tout seul : la carte vérifie le code, efface son PIN
/// bloqué, et reçoit le nouveau dans la même session (UNLOCK PIN efface le PIN, voir `ChipSigning.unlockAndSetPIN`).
///
/// Chaque code faux est compté par la carte et le dernier la bloque pour de bon : le code est validé avant le tap, et
/// jamais renvoyé tout seul (ni après un code faux, ni après une réponse perdue).
@Observable
final class UnlockCardModel {
    enum Screen: Equatable {
        case review
        /// Le code de déblocage, à retaper.
        case code
        case new
        case confirmNew
        /// Nouveau code de déblocage (une seule fois).
        case unlockCode
        /// Réponse perdue : on ne sait pas où en est la carte.
        case unknownOutcome
        /// Plus aucun essai : aucun code ne rouvrira la carte.
        case lockedForGood
        /// Fini. `codeLost` : le nouveau PIN est actif mais son code de déblocage n'a pas pu être montré.
        case done(codeLost: Bool)
    }

    /// Ce qui est dit sous le champ du code.
    enum CodeProblem: Equatable {
        case badFormat
        case wrong(triesLeft: Int)
        /// La vérification après une réponse perdue : le code n'a pas déverrouillé la carte.
        case notUnlocked
    }

    let card: PINCard
    private(set) var screen = Screen.review
    var pukEntry = ""
    var pinEntry = ""
    var pinState = ChimpPinState.entering
    var isShowingTapSheet = false
    private(set) var isBusy = false
    /// Scans lancés : le scan automatique n'a lieu que si aucun n'a démarré pendant sa courte pause.
    private(set) var scanAttempts = 0
    private(set) var problem: ChangePINProblem?
    private(set) var codeProblem: CodeProblem?
    /// Nouveau PUK, en mémoire le temps de l'écran du code seulement.
    private(set) var unlockCode: Data?

    private var puk: Data?
    private var newPIN: String?
    private let unlocking: CardUnlocking

    init(card: PINCard, unlocking: CardUnlocking) {
        self.card = card
        self.unlocking = unlocking
    }

    // MARK: Saisie

    func continueFromReview() {
        guard screen == .review else { return }
        screen = .code
    }

    /// Le code retapé est vérifié ici, avant tout tap : un code mal formé coûterait un essai pour rien.
    func submitCode() {
        guard screen == .code else { return }
        guard let typed = try? Infineon2Go.puk(typed: pukEntry) else {
            codeProblem = .badFormat
            return
        }
        puk = typed
        codeProblem = nil
        screen = .new
    }

    func pinCompleted(_ pin: String) {
        guard pin.count == ChangePINModel.pinLength, pin.allSatisfy(\.isNumber) else { return }
        problem = nil
        pinEntry = ""
        switch screen {
        case .new:
            newPIN = pin
            pinState = .entering
            screen = .confirmNew
        case .confirmNew where pin == newPIN:
            pinState = .entering
            autoScan()
        case .confirmNew:
            newPIN = nil
            pinState = .mismatch
            screen = .new
        default:
            break
        }
    }

    /// Retour d'un écran de saisie ou de la revue. `false` : quitter le parcours.
    func back() -> Bool {
        guard !isBusy else { return true }
        pinEntry = ""
        pinState = .entering
        switch screen {
        case .review: return false
        case .code: screen = .review
        case .new, .confirmNew:
            puk = nil
            newPIN = nil
            screen = .code
        case .unlockCode, .unknownOutcome, .lockedForGood, .done: return false
        }
        return true
    }

    // MARK: Tap

    private func autoScan() {
        isShowingTapSheet = true
        let attempts = scanAttempts
        AutoScan.start(when: { [weak self] in self?.isShowingTapSheet == true && self?.scanAttempts == attempts }) { [weak self] in
            await self?.scan()
        }
    }

    func cancelTapSheet() {
        guard !isBusy else { return }
        isShowingTapSheet = false
    }

    /// Un tap : la carte vérifie sa clé, le code, puis reçoit son nouveau PIN. Une autre carte ne reçoit aucun code.
    func scan() async {
        guard let puk, let newPIN, !isBusy else { return }
        scanAttempts += 1
        isBusy = true
        problem = nil
        defer { isBusy = false }
        do {
            finish(code: try await unlocking.unlock(expectedKey: card.key, puk: puk, newPIN: newPIN))
        } catch ChipError.cancelled {
            return
        } catch ChipError.wrongPUK(let triesLeft) where triesLeft > 0 {
            restartFromCode(.wrong(triesLeft: triesLeft))
        } catch ChipError.wrongPUK, ChipError.cardLockedForGood {
            forgetSecrets()
            isShowingTapSheet = false
            screen = .lockedForGood
        } catch let unknown as UnlockPINOutcomeUnknown {
            // Le nouveau PIN reste en mémoire pour la vérification ; le code, lui, ne repart jamais.
            self.puk = nil
            pukEntry = ""
            isShowingTapSheet = false
            problem = ChangePINProblem(kind: .card(.cardMoved), technicalDetails: OnboardingModel.details(unknown.underlying))
            screen = .unknownOutcome
        } catch {
            problem = Self.problem(for: error)
        }
    }

    /// Après une réponse perdue : un tap qui lit la carte sans jamais renvoyer le code (`ChipSigning.settlePIN`).
    func settle() async {
        guard let newPIN, !isBusy else { return }
        isBusy = true
        problem = nil
        defer { isBusy = false }
        do {
            finish(code: try await unlocking.settle(expectedKey: card.key, newPIN: newPIN))
        } catch ChipError.cancelled {
            return
        } catch ChipError.pinLocked, ChipError.wrongPIN {
            restartFromCode(.notUnlocked)
        } catch {
            problem = Self.problem(for: error)
        }
    }

    private func finish(code: Data?) {
        forgetSecrets()
        isShowingTapSheet = false
        unlockCode = code
        screen = code == nil ? .done(codeLost: true) : .unlockCode
    }

    private func restartFromCode(_ codeProblem: CodeProblem) {
        forgetSecrets()
        isShowingTapSheet = false
        pukEntry = ""
        pinEntry = ""
        pinState = .entering
        self.codeProblem = codeProblem
        screen = .code
    }

    private func forgetSecrets() {
        puk = nil
        newPIN = nil
        pukEntry = ""
    }

    private static func problem(for error: Error) -> ChangePINProblem {
        let details = OnboardingModel.details(error)
        return switch error {
        case ChipError.wrongCard: ChangePINProblem(kind: .otherCard, technicalDetails: details)
        case ChipError.pinUnsupported: ChangePINProblem(kind: .noPIN, technicalDetails: details)
        case let error as ChipError: ChangePINProblem(kind: .card(AccountSetupModel.problemKind(for: error)), technicalDetails: details)
        default: ChangePINProblem(kind: .card(.readFailed), technicalDetails: details)
        }
    }

    /// « I wrote it down » : le code est effacé de la mémoire.
    func acknowledgeUnlockCode() {
        unlockCode = nil
        screen = .done(codeLost: false)
    }

    /// Le retour est bloqué pendant le tap, et après l'envoi du code.
    var blocksLeaving: Bool {
        if isBusy { return true }
        switch screen {
        case .unlockCode, .unknownOutcome: return true
        default: return false
        }
    }
}

extension UnlockCardModel {
    /// La vraie carte (Core NFC). Sur un appareil sans NFC (simulateur), les builds de catalogue prennent une carte factice.
    static func live(card: PINCard) -> UnlockCardModel {
        #if DESIGN_CATALOG
        if !NFCTagReaderSession.readingAvailable {
            return UnlockCardModel(card: card, unlocking: MockCardUnlocking())
        }
        #endif
        return UnlockCardModel(card: card, unlocking: NFCCardUnlocking())
    }
}
