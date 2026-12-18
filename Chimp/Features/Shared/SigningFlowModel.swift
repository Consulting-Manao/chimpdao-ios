import Foundation
import Observation

/// Ce qu'Envoyer, Swap et Vault font signer, chacun avec ses types : préparer avant la session NFC, faire signer la carte
/// ou une passkey du Main, envoyer, puis vérifier une issue incertaine.
protocol SigningService<Draft, Prepared, Signed, Receipt> {
    associatedtype Draft
    associatedtype Prepared
    associatedtype Signed
    associatedtype Receipt

    /// Appels réseau à faire avant la session NFC (limite Apple de 60 s) : rien n'est signé.
    func prepare(_ draft: Draft) async throws -> Prepared
    /// Juste avant le tap qui signe (réseau, avant la session NFC) : refait la préparation si l'autorisation n'a plus
    /// 20 ledgers devant elle (`EXPIRATION_MARGIN_LEDGERS`). Sinon, la renvoie telle quelle.
    func refreshedIfNeeded(_ prepared: Prepared) async throws -> Prepared
    /// Premier tap de l'ordre « tap puis PIN » : quelle carte, avec ou sans PIN ; sans PIN, elle signe dans le même tap.
    /// Une carte qui ne peut pas signer est refusée (`ChipError.cardNotAccepted`), sans rien lui envoyer d'autre.
    func readCard(for prepared: Prepared) async throws -> CardRead<Signed>
    /// Session NFC de signature : clé de la carte vérifiée, puis VERIFY PIN si la carte en a un, puis SIGN.
    /// `onlyCard` : seulement cette carte (second tap de l'ordre « tap puis PIN »). Le PIN n'est jamais gardé.
    func sign(_ prepared: Prepared, pin: String?, onlyCard: ChipPublicKey?) async throws -> Signed
    /// Main : une de ses passkeys signe (feuille du système).
    func signWithPasskey(_ prepared: Prepared) async throws -> Signed
    /// Carte du compte connue sur ce téléphone, `nil` si ce n'est pas une carte du compte.
    func knownCard(_ key: ChipPublicKey) -> KnownCard?
    /// La trace que l'envoi suivra, connue **avant** l'envoi : gardée sur le téléphone dès le retour de la carte (revue
    /// de sécurité F7), pour qu'une app tuée pendant l'envoi ne permette jamais une nouvelle signature.
    func trace(for signed: Signed) throws -> PaymentTrace
    /// Après le tap : frais par le compte de frais, envoi, attente de la confirmation. Toute erreur est un
    /// `PaymentFailure` : l'autorisation signée a pu sortir du téléphone, l'issue se vérifie avec `check`.
    func submit(_ signed: Signed, onProgress: @escaping (PaymentProgress) -> Void) async throws -> Receipt
    /// « Check again » (question 16) : envoyé, peut encore passer, attendre, rien n'est parti, ou impossible à dire.
    func check(_ trace: PaymentTrace) async throws -> PaymentCheck
    /// L'opération signée à l'issue incertaine gardée sur le téléphone (un seul emplacement pour Envoyer, Swap et Vault :
    /// aucune nouvelle signature tant qu'une issue est inconnue).
    var pendingSend: PendingSend? { get }
    func setPendingSend(_ pending: PendingSend?) throws
    /// Page d'une transaction dans l'explorateur.
    func explorerURL(transactionHash: String) -> URL?
}

/// Ce que la vérification a figé : le tiroir qui signe.
protocol SigningDraft: Equatable {
    var drawer: SendDrawer { get }
}

/// Premier tap de l'ordre « tap puis PIN » : la carte lue, et sa signature si elle n'a pas de PIN.
struct CardRead<Signed> {
    let check: CardCheck
    let signed: Signed?
}

/// La signature d'Envoyer, Swap et Vault, une seule fois pour les trois : PIN et tap dans l'ordre choisi, ou une passkey du
/// Main ; une seule préparation et une seule signature à la fois ; rien n'interrompt la signature ni l'envoi
/// (`isSigningLocked`) ; l'opération signée est gardée sur le téléphone **avant** l'envoi (revue F7) ; une issue incertaine
/// est revérifiée (« Check again »), jamais devinée, et « Nothing was sent » seulement quand c'est certain ; tant que
/// l'autorisation signée peut servir, « Try again » la renvoie telle quelle (revue F3).
///
/// Chaque parcours garde son brouillon (destinataire, devis, vault) et dit ce qui lui est propre : ce qu'il garde sur le
/// téléphone (`record`), son reçu (`receipt`), ce qu'il dit d'une préparation ratée (`preparationFailed`).
@Observable
class SigningFlowModel<Draft: SigningDraft, Prepared: Sendable, Signed, Receipt: Equatable> {
    typealias Stage = SigningStage<Receipt>

    let signingOrder: SigningOrder
    let timing: FlowTiming
    private(set) var stage: Stage = .idle
    /// Ce qui sera signé, figé au passage à la vérification.
    var draft: Draft?
    /// PIN tapé : gardé en mémoire le temps de la signature seulement, jamais enregistré ni journalisé.
    var pin = ""
    var pinState: ChimpPinState = .entering
    /// Longueur du PIN des cartes.
    let pinLength = 4
    /// Carte lue au premier tap (ordre « tap puis PIN »).
    private(set) var cardCheck: CardCheck?
    /// Ce qui a été signé, gardé en mémoire pour le renvoyer tel quel (revue F3) ; jamais après un redémarrage.
    private(set) var signed: Signed?
    /// Problème dans la feuille du tap après un échec **avant** toute signature (carte refusée, NFC, réseau) :
    /// rien n'a été signé, on peut retaper.
    private(set) var tapProblem: TapProblem?
    /// Après le PIN (ou « Scan my card ») : la signature se prépare encore (réseau), la fenêtre NFC d'iOS n'est pas
    /// encore ouverte. La feuille dit « Getting ready… » au lieu de « Hold your card » (demande de Barth du 2026-11-05).
    private(set) var isGettingReady = false
    /// Texte technique du dernier problème (« Technical details », pour le support).
    var technicalDetails: String?

    /// Opération signée dont l'issue n'est pas certaine : gardée sur le téléphone jusqu'à ce qu'elle le soit.
    private(set) var pending: PendingSend?
    /// L'opération en attente sur laquelle le parcours s'est ouvert (rouvert, ou app relancée) : l'écran d'état remplace
    /// le brouillon, et « Try again » n'existe pas (il n'y a pas de brouillon).
    private(set) var resumed: PendingSend?
    var resumedPending: Bool { resumed != nil }
    /// Une opération d'un autre parcours attend son issue : rien ne se signe avant (un seul emplacement).
    private(set) var blockedByPendingPayment = false
    /// Vérification en cours de l'opération qui bloque (« Check again »).
    private(set) var isCheckingPendingPayment = false
    /// Le téléphone n'a pas pu enregistrer l'opération en attente (rare) : l'écran le dit.
    private(set) var pendingSaveFailed = false
    /// Pourquoi l'envoi a échoué après la signature (réseau, compte de frais, refus de Stellar…), pour l'écran d'attente.
    private(set) var failureReason: SendFailureReason?
    /// La revérification prévue à l'expiration de l'autorisation.
    private(set) var waitTask: Task<Void, Never>?

    /// Appelé par « Done » à la fin du parcours.
    var onExit: (() -> Void)?

    private let service: any SigningService<Draft, Prepared, Signed, Receipt>
    private var prepared: Prepared?
    /// Préparation lancée par « Looks good », encore en cours (le PIN se tape pendant ce temps).
    private var preparation: Task<Prepared, Error>?
    /// Le dernier scan (pause, attente de la préparation, session NFC) : « Cancel » l'arrête s'il tourne encore.
    private var scan: Task<Void, Never>?
    /// Une passkey du Main approuve, pas une carte (choisie, ou le Main n'a que des passkeys).
    private var approvesWithPasskey = false
    private var hasLoaded = false

    init(service: any SigningService<Draft, Prepared, Signed, Receipt>, signingOrder: SigningOrder, timing: FlowTiming) {
        self.service = service
        self.signingOrder = signingOrder
        self.timing = timing
    }

    // MARK: Ce que chaque parcours dit

    /// L'écran de départ (tiroirs, soldes).
    func load() async {}

    /// L'opération en attente est-elle de ce parcours (il la reprend) ou d'un autre (elle bloque) ?
    func resumes(_ pending: PendingSend) -> Bool { true }

    /// Ce que le téléphone garde de cette opération signée, avant l'envoi.
    func record(_ signed: Signed, trace: PaymentTrace) -> PendingSend {
        preconditionFailure("Chaque parcours dit ce qu'il garde")
    }

    /// Le reçu d'une opération en attente, confirmée par `check`.
    func receipt(for pending: PendingSend, transactionHash: String) -> Receipt? {
        preconditionFailure("Chaque parcours dit son reçu")
    }

    /// Préparation, passkey ou préparation refaite avant le tap ratée : rien n'a été signé, la vérification dit pourquoi.
    func preparationFailed(_ error: Error) async {}

    /// Les erreurs de la préparation refaite juste avant le tap qui ramènent à la vérification (le prix a bougé…) ;
    /// toute autre reste un problème du tap, à retaper.
    func returnsToReview(_ error: Error) -> Bool { false }

    /// L'envoi a échoué : ce que le parcours relit avant de vérifier l'issue.
    func sendFailed(_ signed: Signed) async {}

    // MARK: Chargement

    /// Une opération signée attend son issue : la sienne est revérifiée au lieu d'un nouveau brouillon ; celle d'un autre
    /// parcours bloque toute signature jusqu'à « Check again » (l'écran s'affiche quand même).
    func loadIfNeeded() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        guard let waiting = service.pendingSend else { return await load() }
        pending = waiting
        if resumes(waiting) {
            resumed = waiting
            await check()
        } else {
            blockedByPendingPayment = true
            await load()
        }
    }

    /// « Check again » sur l'opération qui bloque. Issue certaine (partie, ou rien n'est parti) : elle est effacée et la
    /// signature redevient possible (`true`). Sinon elle reste (son parcours montre le détail).
    func clearBlockingPayment() async -> Bool {
        guard blockedByPendingPayment, let waiting = pending, !isCheckingPendingPayment else { return false }
        isCheckingPendingPayment = true
        defer { isCheckingPendingPayment = false }
        do {
            switch try await service.check(waiting.trace) {
            case .sent, .nothingSent:
                try? service.setPendingSend(nil)
                pending = nil
                blockedByPendingPayment = false
                return true
            case .pending, .waiting, .undetermined:
                return false
            }
        } catch {
            technicalDetails = error.technicalDetails
            return false
        }
    }

    // MARK: Vérification → PIN / tap

    /// Rien ne doit interrompre ces étapes : retour par glissement, fermeture des feuilles et bouton retour bloqués.
    var isSigningLocked: Bool {
        switch stage {
        case .preparing, .scanning, .sending, .checking, .finished: true
        case .idle, .choosingApprover, .enteringPin, .waitingForTap, .wrongCard: false
        }
    }

    /// Feuille de signature (qui approuve, PIN ou tap) affichée.
    var isSigningSheetPresented: Bool {
        switch stage {
        case .choosingApprover, .enteringPin, .waitingForTap, .scanning: true
        case .idle, .preparing, .sending, .checking, .finished, .wrongCard: false
        }
    }

    /// Écran d'état (envoi en cours, issue) à la place de la vérification.
    var showsStatus: Bool {
        switch stage {
        case .sending, .checking, .finished: true
        case .idle, .preparing, .choosingApprover, .enteringPin, .waitingForTap, .scanning, .wrongCard: false
        }
    }

    /// Les étapes de la signature, dans l'ordre choisi. Sert aux libellés « Step 1 of 2 · PIN ».
    var signingSteps: [SigningStep] {
        guard let drawer = draft?.drawer else { return [] }
        if let cardCheck, !cardCheck.usesPin {
            // Ordre « tap puis PIN » : la carte lue n'a pas de PIN, le premier tap signe directement.
            return [.tapToSign]
        }
        switch (signingOrder, drawer.usesPin) {
        case (_, false): return [.tapToSign]
        case (.pinThenTap, true): return [.pin, .tapToSign]
        case (.tapThenPin, true): return [.tapToRead, .pin, .tapToSign]
        }
    }

    /// Étape affichée dans la feuille.
    var currentSigningStep: SigningStep? {
        switch stage {
        case .enteringPin: .pin
        case .waitingForTap(let step), .scanning(let step): step
        case .idle, .preparing, .choosingApprover, .sending, .checking, .finished, .wrongCard: nil
        }
    }

    /// « Looks good » : prépare la signature (réseau, avant toute session NFC). Un Main qui a des cartes et des passkeys
    /// demande d'abord laquelle approuve ; un Main qui n'a que des passkeys ouvre la feuille des passkeys une fois prêt.
    /// Avec une carte, si le PIN vient d'abord, son pavé s'ouvre tout de suite et la préparation se fait pendant la
    /// saisie ; sinon le scan démarre dès qu'elle est prête.
    /// Ignoré si une signature est déjà en cours : impossible de signer deux fois.
    func confirmReview() {
        guard stage == .idle, let draft, !blockedByPendingPayment else { return }
        technicalDetails = nil
        let task = Task { try await service.prepare(draft) }
        preparation = task
        startApproval(draft.drawer.approval)
        Task {
            do {
                let ready = try await task.value
                guard preparation == task else { return }
                prepared = ready
                preparation = nil
                preparationDone()
            } catch {
                // Annulée par « Cancel » : `cancelSigning` a déjà tout remis à zéro.
                guard preparation == task else { return }
                preparation = nil
                await approvalFailed(error)
            }
        }
    }

    /// La préparation lancée : le choix si le Main a les deux sortes ; une carte (son PIN tout de suite s'il vient
    /// d'abord) ; ou la passkey, une fois prêt.
    private func startApproval(_ route: ApprovalRoute) {
        approvesWithPasskey = route == .passkey
        switch route {
        case .choice: stage = .choosingApprover
        case .card where signingSteps.first == .pin: beginSigning()
        case .card, .passkey: stage = .preparing
        }
    }

    /// La préparation a abouti : ce qui attendait reprend.
    private func preparationDone() {
        guard stage == .preparing else { return }
        approvesWithPasskey ? approveWithPasskey() : beginSigning()
    }

    /// « A card » : la suite habituelle (PIN, tap), la préparation continue derrière.
    func chooseCard() {
        guard stage == .choosingApprover else { return }
        if prepared != nil || signingSteps.first == .pin { beginSigning() } else { stage = .preparing }
    }

    /// « A passkey » : la feuille du système dès que c'est prêt.
    func choosePasskey() {
        guard stage == .choosingApprover else { return }
        approvesWithPasskey = true
        if prepared != nil { approveWithPasskey() } else { stage = .preparing }
    }

    /// L'autorisation refaite si elle arrive à expiration, puis la feuille des passkeys, puis l'envoi.
    private func approveWithPasskey() {
        stage = .preparing
        Task {
            do {
                guard let current = prepared else { throw CancellationError() }
                let fresh = try await service.refreshedIfNeeded(current)
                prepared = fresh
                let signed = try await service.signWithPasskey(fresh)
                self.signed = signed
                await send(signed)
            } catch {
                await approvalFailed(error)
            }
        }
    }

    private func beginSigning() {
        pin = ""
        pinState = .entering
        cardCheck = nil
        tapProblem = nil
        switch signingSteps.first {
        case .pin: stage = .enteringPin
        case .tapToRead: autoScan(.tapToRead)
        case .tapToSign, nil: autoScan(.tapToSign)
        }
    }

    /// PIN complet : le tap qui signe démarre tout seul. Le PIN n'est envoyé à la carte que pendant ce tap.
    func pinEntered(_ value: String) {
        guard stage == .enteringPin, value.count == pinLength else { return }
        pin = value
        tapProblem = nil
        autoScan(.tapToSign)
    }

    /// La fenêtre NFC d'iOS s'ouvre sans « Scan my card » (après le PIN, « Looks good » ou « Try again »). La feuille du
    /// tap reste derrière : elle sert à retaper après une annulation ou un échec.
    private func autoScan(_ step: SigningStep) {
        stage = .waitingForTap(step)
        startScan(after: timing.scanPause)
    }

    /// « Scan my card » : ouvre la session NFC.
    func scanCard() {
        startScan(after: .zero)
    }

    private func startScan(after pause: Duration) {
        guard case .waitingForTap(let step) = stage, prepared != nil || preparation != nil else { return }
        stage = .scanning(step)
        isGettingReady = true
        tapProblem = nil
        scan = Task {
            if pause > .zero { try? await Task.sleep(for: pause) }
            // PIN tapé plus vite que le réseau : on attend la préparation. Ratée, `confirmReview` revient à la vérification.
            guard !Task.isCancelled, let current = await readyPrepared() else {
                isGettingReady = false
                return
            }
            do {
                // Autorisation refaite si elle arrive à expiration (réseau, avant la session NFC).
                let fresh = try await service.refreshedIfNeeded(current)
                prepared = fresh
                // La session NFC s'ouvre maintenant.
                isGettingReady = false
                switch step {
                case .tapToRead:
                    let read = try await service.readCard(for: fresh)
                    cardCheck = read.check
                    if let signed = read.signed {
                        // Carte sans PIN : elle a signé dans le même tap.
                        pin = ""
                        self.signed = signed
                        await send(signed)
                    } else {
                        stage = .enteringPin
                    }
                case .tapToSign, .pin:
                    let signed = try await service.sign(fresh, pin: pinForSigning, onlyCard: cardCheck?.publicKey)
                    pin = ""
                    self.signed = signed
                    await send(signed)
                }
            } catch {
                isGettingReady = false
                await handleTapError(error, step: step)
            }
        }
    }

    /// Échec **avant** toute signature : rien n'est parti. Annulation : retour à la feuille, sans message ni nouvelle
    /// fenêtre NFC. Le PIN n'est effacé que s'il est en cause ; sinon il reste en mémoire pour retaper (« PIN ready »), et
    /// il sera effacé à la signature ou à l'annulation.
    private func handleTapError(_ error: Error, step: SigningStep) async {
        switch error {
        case ChipError.cancelled:
            stage = .waitingForTap(step)
        case ChipError.wrongPIN(let retriesLeft):
            pin = ""
            pinState = .wrong(triesLeft: retriesLeft)
            stage = .enteringPin
        case ChipError.pinLocked:
            pin = ""
            pinState = .blocked
            stage = .enteringPin
        case ChipError.pinRequired:
            // La carte a un PIN que l'app ne pensait pas nécessaire : on le demande, puis on retape.
            pin = ""
            pinState = .entering
            stage = .enteringPin
        case ChipError.cardNotAccepted(let tapped):
            // C7 : rien n'a été envoyé à cette carte après la lecture de sa clé (ni PIN, ni signature).
            technicalDetails = error.technicalDetails
            stage = .wrongCard(wrongCard(tapped: tapped), retry: step == .tapToRead ? .tapToRead : .tapToSign)
        case let error where returnsToReview(error):
            await approvalFailed(error)
        default:
            tapProblem = (error as? ChipError).map { .card(AccountSetupModel.problemKind(for: $0)) } ?? .network
            technicalDetails = error.technicalDetails
            stage = .waitingForTap(step == .tapToRead ? .tapToRead : .tapToSign)
        }
    }

    /// C7 : quelle carte a été tapée, laquelle était attendue, et pourquoi elle ne pouvait pas signer.
    private func wrongCard(tapped: ChipPublicKey) -> WrongCard {
        let known = service.knownCard(tapped)
        if let first = cardCheck, first.publicKey != nil, first.publicKey != tapped {
            // Second tap de l'ordre « tap puis PIN » : le PIN saisi est celui de la carte lue au premier tap.
            return WrongCard(reason: .notTheSameCard, tapped: known, needed: KnownCard(name: first.cardName, color: first.cardColor))
        }
        switch draft?.drawer.kind {
        case let .card(name, color):
            return WrongCard(reason: known == nil ? .notYours : .otherWallet, tapped: known, needed: KnownCard(name: name, color: color))
        case .main, nil:
            return WrongCard(reason: .notYours, tapped: known, needed: nil)
        }
    }

    /// « Try again with your … card » (C7) : nouveau scan, avec le PIN déjà saisi s'il y en a un.
    func retryAfterWrongCard() {
        guard case .wrongCard(_, let retry) = stage else { return }
        autoScan(retry)
    }

    /// PIN à envoyer : seulement si la carte en a un.
    private var pinForSigning: String? {
        let cardUsesPin = cardCheck?.usesPin ?? draft?.drawer.usesPin ?? false
        return cardUsesPin && !pin.isEmpty ? pin : nil
    }

    /// La signature préparée, ou la préparation encore en cours ; `nil` si elle a échoué ou a été annulée.
    private func readyPrepared() async -> Prepared? {
        if let prepared { return prepared }
        return try? await preparation?.value
    }

    /// « Cancel » ou feuille fermée : retour à la vérification, rien n'a été signé. Impossible pendant un scan.
    func cancelSigning() {
        switch stage {
        case .choosingApprover, .enteringPin, .waitingForTap, .wrongCard:
            scan?.cancel()
            resetSigning()
        case .idle, .preparing, .scanning, .sending, .checking, .finished:
            break
        }
    }

    private func resetSigning() {
        preparation?.cancel()
        preparation = nil
        pin = ""
        pinState = .entering
        cardCheck = nil
        prepared = nil
        tapProblem = nil
        // Retour à la vérification : la feuille « Getting ready » disparaît en même temps, sans attendre la tâche du scan
        // (course visible dans les tests en Release, 2026-11-06).
        isGettingReady = false
        stage = .idle
    }

    /// Rien n'est parti : retour à la vérification, la raison dite (rien si la feuille des passkeys a été fermée).
    private func approvalFailed(_ error: Error) async {
        resetSigning()
        guard !PasskeyError.wasClosed(error) else { return }
        technicalDetails = error.technicalDetails
        await preparationFailed(error)
    }

    // MARK: Envoi et issue

    /// Après la signature : envoi, puis le reçu ; sinon l'issue est vérifiée (`check`), jamais devinée.
    private func send(_ signed: Signed) async {
        stage = .sending(.checking)
        // Un renvoi (« Try again » pendant l'attente) : l'autorisation est déjà sortie une fois et peut encore servir.
        let alreadyOut = pending != nil
        // Revue de sécurité F7 : gardée sur le téléphone dès le retour de la carte, avant l'envoi (effacée par `finish`).
        // Un renvoi garde la trace de la première sortie (son hash). Revue de sécurité F-352b0d8dfb : si elle ne peut pas
        // être gardée, rien ne part. Sinon, un redémarrage laisserait signer une seconde fois pendant que la première
        // autorisation peut encore servir.
        if !alreadyOut {
            do {
                let waiting = record(signed, trace: try service.trace(for: signed))
                try service.setPendingSend(waiting)
                pending = waiting
            } catch {
                technicalDetails = error.technicalDetails
                failureReason = .notSaved
                return finish(with: .nothingSent)
            }
        }
        do {
            let receipt = try await service.submit(signed) { [weak self] progress in
                self?.stage = .sending(progress)
            }
            finish(with: .sent(receipt))
        } catch {
            technicalDetails = error.technicalDetails
            failureReason = SendFailureReason(error)
            await sendFailed(signed)
            guard let failure = error as? PaymentFailure else {
                // Sans trace, l'erreur est d'avant la sortie de l'entrée signée (compte de frais, lecture). Rien n'est
                // parti cette fois ; après une première sortie, seule la vérification peut conclure.
                if alreadyOut { await check() } else { finish(with: .nothingSent) }
                return
            }
            keepPending(record(signed, trace: failure.trace))
            await check()
        }
    }

    /// L'opération en attente, sortie du téléphone, en mémoire et sur le téléphone ; un échec d'écriture est dit (« ne
    /// réessayez pas avant d'avoir vérifié »).
    private func keepPending(_ waiting: PendingSend) {
        pending = waiting
        do {
            try service.setPendingSend(waiting)
        } catch {
            pendingSaveFailed = true
        }
    }

    /// « Check again ».
    func checkAgain() {
        switch stage {
        case .finished(.notConfirmed), .finished(.undetermined):
            // L'étape change avant la tâche : un second tap ne relance rien.
            stage = .checking
            Task { await check() }
        default:
            break
        }
    }

    private func check() async {
        guard let pending else { return }
        waitTask?.cancel()
        stage = .checking
        do {
            switch try await service.check(pending.trace) {
            case .sent(let hash):
                guard let receipt = receipt(for: pending, transactionHash: hash) else { return }
                finish(with: .sent(receipt))
            case .pending:
                stage = .finished(.notConfirmed)
            case .waiting(_, let end):
                stage = .finished(.waiting(until: end))
                scheduleCheck(at: end)
            case .nothingSent:
                finish(with: .nothingSent)
            case .undetermined(let reason):
                technicalDetails = [technicalDetails, reason].compactMap { $0 }.joined(separator: "\n")
                stage = .finished(.undetermined)
            }
        } catch {
            // La vérification elle-même a échoué (réseau) : on ne conclut rien.
            technicalDetails = error.technicalDetails
            stage = .finished(.undetermined)
        }
    }

    /// Revérifie tout seul quand l'autorisation a expiré. L'heure affichée est une estimation : si le ledger n'est
    /// pas encore fermé, la vérification redonne une nouvelle heure.
    private func scheduleCheck(at end: Date) {
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)) + (self?.timing.expiryMargin ?? .zero))
            guard !Task.isCancelled, let self else { return }
            // Ne pas se laisser annuler par `check`, qui annule l'attente en cours : c'est elle qui l'appelle.
            waitTask = nil
            await check()
        }
    }

    /// Issue certaine : l'opération en attente est effacée du téléphone.
    private func finish(with outcome: SigningOutcome<Receipt>) {
        waitTask?.cancel()
        pending = nil
        try? service.setPendingSend(nil)
        stage = .finished(outcome)
    }

    /// Page de la transaction dans l'explorateur (issue incertaine), si un hash est connu.
    var explorerURL: URL? {
        pending?.trace.transactionHash.flatMap(service.explorerURL(transactionHash:))
    }

    /// Revue de sécurité F3, partie 2 (décision de Pamphile du 2026-10-19) : tant que l'autorisation signée n'a pas
    /// expiré (« Not sent », `waiting`), « Try again » la renvoie **telle quelle** dans une nouvelle transaction, sans
    /// nouvelle signature. Même nonce : quoi qu'il arrive à la première (retenue par un serveur, envoyée plus tard), une
    /// seule des deux peut s'exécuter. Seulement si elle est encore en mémoire : après un redémarrage de l'app, on attend
    /// son expiration (une nouvelle signature n'est demandée qu'après « Nothing was sent », expiration confirmée).
    /// Un swap Soroswap dont l'échéance (5 minutes au plus) est passée échouera de nouveau : on attend alors l'expiration.
    var canResend: Bool {
        guard case .finished(.waiting) = stage else { return false }
        return signed != nil
    }

    func resend() {
        guard canResend, let signed else { return }
        waitTask?.cancel()
        technicalDetails = nil
        failureReason = nil
        stage = .sending(.checking)
        Task { await send(signed) }
    }

    /// « Try again » après « Nothing was sent » (certain) : retour à la vérification, avec le même brouillon.
    var canTryAgain: Bool {
        stage == .finished(.nothingSent) && draft != nil && !resumedPending
    }

    func tryAgain() {
        guard canTryAgain else { return }
        prepared = nil
        signed = nil
        technicalDetails = nil
        failureReason = nil
        stage = .idle
    }

    /// Fin du parcours : retour au Wallet. Une opération en attente reste enregistrée (le parcours la rouvrira).
    func finish() {
        waitTask?.cancel()
        onExit?()
    }
}

/// Où en est la signature.
enum SigningStage<Receipt: Equatable>: Equatable {
    /// Sur la vérification.
    case idle
    /// Appels réseau avant la session NFC, ou la feuille des passkeys.
    case preparing
    /// Main avec cartes et passkeys : laquelle approuve.
    case choosingApprover
    /// Feuille du PIN.
    case enteringPin
    /// Feuille « approchez la carte », en attente de « Scan my card ».
    case waitingForTap(SigningStep)
    /// Session NFC en cours : rien ne doit l'interrompre.
    case scanning(SigningStep)
    /// Signé, envoi en cours (« Sending… »).
    case sending(PaymentProgress)
    /// C7 : la carte tapée ne peut pas signer ; rien n'a été envoyé. `retry` : le tap à refaire.
    case wrongCard(WrongCard, retry: SigningStep)
    /// Vérification de l'issue (« Check again »).
    case checking
    /// Issue connue ou affichée.
    case finished(SigningOutcome<Receipt>)

    /// Son à jouer en arrivant sur cette étape : la carte vient de signer (confirmation), l'argent est arrivé (money),
    /// mauvaise carte (hurt), rien n'est parti (error).
    var sound: ChimpSound? {
        switch self {
        case .sending: .confirmation
        case .finished(.sent): .money
        case .wrongCard: .hurt
        case .finished(.nothingSent), .finished(.waiting): .error
        default: nil
        }
    }
}

/// Issue d'une opération, une fois la carte passée.
enum SigningOutcome<Receipt: Equatable>: Equatable {
    /// Confirmé sur la chaîne : le reçu.
    case sent(Receipt)
    /// Envoyé, pas encore confirmé : « Check again », jamais « Send again ».
    case notConfirmed
    /// Pas parti, mais l'autorisation signée peut encore servir jusqu'à l'heure dite : « Not sent. Please wait until
    /// {heure} before trying again » ; revérifié tout seul à la fin.
    case waiting(until: Date)
    /// Certain : rien n'est parti (l'autorisation a expiré sans servir).
    case nothingSent
    /// Impossible de trancher pour l'instant.
    case undetermined
}

/// Ordre du PIN et du tap.
enum SigningOrder: String, CaseIterable, Identifiable {
    /// Vérification → PIN → un tap qui vérifie la carte, envoie le PIN et signe.
    case pinThenTap
    /// Vérification → tap (lecture de la carte) → PIN → second tap qui signe. iOS ne permet pas de taper
    /// le PIN pendant que sa fenêtre NFC est ouverte : d'où le second tap.
    case tapThenPin

    var id: String { rawValue }
}

/// Une étape de la signature, telle que l'utilisateur la voit.
enum SigningStep: Equatable {
    case pin
    /// Premier tap de l'ordre « tap puis PIN » : lecture seule, rien n'est signé.
    case tapToRead
    /// Le tap qui signe.
    case tapToSign
}

/// Pourquoi un envoi n'est pas passé, **après** la signature (l'autorisation a pu sortir du téléphone : on attend
/// quand même son expiration avant de dire « Nothing was sent »).
enum SendFailureReason: Equatable {
    /// Stellar injoignable (réseau, RPC).
    case network
    /// Le compte de frais n'a pas pu payer (vide, trop cher, pas de passkey).
    case feeAccount
    /// Aucun `recovery_id` accepté : la signature de la carte ne correspond pas.
    case signatureRejected
    /// Refus de Stellar (simulation, envoi ou transaction échouée).
    case refused
    /// Le téléphone n'a pas pu garder l'opération signée avant de l'envoyer : rien n'est parti.
    case notSaved

    init?(_ error: Error) {
        let underlying = (error as? PaymentFailure)?.underlying ?? error
        switch underlying {
        case is FeeAccountError: self = .feeAccount
        case StellarError.signatureRejected: self = .signatureRejected
        case StellarError.rpc, StellarError.sendUnanswered, is URLError: self = .network
        case StellarError.notConfirmed: return nil
        default: self = .refused
        }
    }
}

/// C7 · Wrong card : la carte tapée, celle qu'il fallait, et pourquoi.
struct WrongCard: Equatable {
    enum Reason: Equatable {
        /// Wallet d'une carte : une autre carte du compte a été tapée (« Wrong banana! »).
        case otherWallet
        /// Une carte qui n'est pas du compte.
        case notYours
        /// Ordre « tap puis PIN » : au second tap, pas la carte lue au premier (le PIN saisi est le sien).
        case notTheSameCard
    }

    let reason: Reason
    /// Carte tapée, si c'est une carte du compte connue sur ce téléphone.
    let tapped: KnownCard?
    /// Carte attendue ; `nil` depuis le Main account (n'importe quelle carte du compte).
    let needed: KnownCard?
}

/// Échec d'un tap, avant toute signature : rien n'est parti (la carte refusée a son écran, C7).
enum TapProblem: Equatable {
    /// Erreur NFC ou de la carte : messages de Chimpy de l'onboarding.
    case card(OnboardingProblem.Kind)
    /// Préparation refaite juste avant le tap, ratée (réseau).
    case network
}

@MainActor
extension PasskeyError {
    /// La personne a fermé la feuille : rien à dire, rien n'est parti.
    static func wasClosed(_ error: Error) -> Bool { (error as? PasskeyError)?.fault == .cancelled }

    /// Ce que l'écran dit quand une passkey n'a pas approuvé.
    var approvalMessage: String { PasskeyChangeModel.message(for: self, signing: true) }
}
