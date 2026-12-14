import Foundation
import Observation

/// ViewModel du parcours Envoyer (C1 → C9), partagé par tous ses écrans : destinataire, tiroir source,
/// actif, montant, puis (étapes B et C) vérification, signature et envoi.
///
/// **Move** (E1, E2) : le même parcours, sans C1. Déplacer de l'argent entre ses tiroirs est un `SAC.transfer` comme un
/// envoi, vers l'adresse d'un de ses tiroirs (`moveFunds` du terminal, ARCHITECTURE §3.9) : même préparation, mêmes
/// ordres (Pocket : ordre 1, seulement sa carte ; Main : ordre 2, n'importe quelle carte), mêmes feuilles et issues.
///
/// Ne fait aucun calcul crypto et ne connaît que le protocole `SendService`. La vérification des adresses
/// passe par `StellarAddressParser` (SDK Stellar).
@Observable
final class SendFlowModel {
    /// Envoyer vers une adresse, ou déplacer entre ses propres tiroirs.
    enum FlowKind: Equatable {
        case send
        case move
    }

    enum LoadPhase: Equatable {
        case loading
        case loaded
        case failed
    }

    /// État du champ d'adresse (C1).
    enum RecipientState: Equatable {
        case empty
        case invalid(RecipientIssue)
        case valid(StellarRecipient)
    }

    /// Problème de montant (C2). Montant nul : pas de message, bouton désactivé.
    enum AmountIssue: Equatable {
        /// Plus que le solde du tiroir choisi. `available` = solde déjà formaté avec son code.
        case insufficient(drawer: String, available: String)
    }

    // MARK: État

    private(set) var loadPhase: LoadPhase = .loading
    private(set) var context: SendContext?

    /// Texte du champ d'adresse (C1), tel que tapé ou collé.
    var addressText = "" {
        didSet {
            if addressText != oldValue {
                chosenContact = nil
                scanIssue = nil
            }
        }
    }
    /// Memo ID facultatif, seulement pour une adresse G (C1).
    var memoText = ""
    /// Destinataire choisi dans les récents : donne son nom tant que l'adresse n'a pas été modifiée.
    private(set) var chosenContact: SendContact?

    private(set) var selectedDrawerID = "main"
    /// Move : tiroir d'arrivée (`nil` pour un envoi, ou tant que les tiroirs ne sont pas lus).
    private(set) var destinationDrawerID: String?
    private(set) var asset: SendAsset = .usdc
    private(set) var amount = AmountEntry()
    /// Augmente à chaque touche refusée : déclenche un retour haptique.
    private(set) var rejectedKeyCount = 0

    // Navigation (écrans poussés par `navigationDestination(isPresented:)`).
    var isAmountPresented = false
    var isReviewPresented = false
    var isDrawerSheetPresented = false
    /// Move : feuille « Where should it go? ».
    var isDestinationSheetPresented = false
    var isAssetSheetPresented = false

    /// Montant et destinataire figés pour la vérification (C4).
    private(set) var draft: SendDraft?

    let kind: FlowKind

    // Signature (C4 → C5 / C6).
    let signingOrder: SigningOrder
    private(set) var signingStage: SigningStage = .idle
    /// PIN tapé : gardé en mémoire le temps de la signature seulement, jamais enregistré ni journalisé.
    var pin = ""
    var pinState: ChimpPinState = .entering
    /// Carte lue au premier tap (ordre « tap puis PIN »).
    private(set) var cardCheck: CardCheck?
    private var prepared: PreparedSend?
    /// Préparation lancée par « Looks good », encore en cours (le PIN se tape pendant ce temps).
    private var preparation: Task<PreparedSend, Error>?
    /// Une passkey du Main approuve, pas une carte (choisie, ou le Main n'a que des passkeys).
    private var approvesWithPasskey = false
    private(set) var signed: SignedSend?
    /// Message si la préparation a échoué (rien n'a été envoyé), sous « Looks good ».
    private(set) var signingErrorMessage: String?
    /// Problème dans la feuille du tap après un échec **avant** toute signature (carte refusée, NFC, réseau) :
    /// rien n'a été signé, on peut retaper.
    private(set) var tapProblem: TapProblem?
    /// Après le PIN (ou « Scan my card ») : la signature se prépare encore (réseau), la fenêtre NFC d'iOS n'est pas
    /// encore ouverte. La feuille dit « Getting ready… » au lieu de « Hold your card » (demande de Barth du 2026-11-05).
    private(set) var isGettingReady = false
    /// Texte technique du dernier problème (« Technical details », pour le support).
    private(set) var technicalDetails: String?

    /// Paiement signé dont l'issue n'est pas certaine : gardé sur le téléphone jusqu'à ce qu'elle le soit.
    private(set) var pending: PendingSend?
    /// Ce qui a été signé, pour les écrans d'après (envoi, C9, reçu, issue incertaine).
    private(set) var summary: SendSummary?
    /// Le parcours s'est ouvert sur un paiement en attente (Envoyer rouvert, ou app relancée) : l'écran d'état
    /// remplace C1, et « Try again » n'existe pas (il n'y a plus de brouillon).
    private(set) var resumedPending = false
    /// Le téléphone n'a pas pu enregistrer le paiement en attente (rare) : l'écran le dit.
    private(set) var pendingSaveFailed = false
    var isReceiptPresented = false
    /// Pourquoi l'envoi a échoué après la signature (réseau, serveur de frais, refus de Stellar…), pour l'écran d'attente.
    private(set) var failureReason: SendFailureReason?
    private var waitTask: Task<Void, Never>?
    /// Longueur du PIN des cartes : ⚠️ à confirmer avec Pamphile (le VERIFY PIN Infineon accepte 4 à 62 octets).
    let pinLength = 4

    private let service: SendService
    private var hasLoaded = false

    /// Appelé par « Done » à la fin du parcours (retour au Wallet).
    var onExit: (() -> Void)?

    /// `initialDrawerID` : tiroir « From » choisi d'avance (Send ou Move depuis la page d'un tiroir, B2 et B3) ; Main sinon.
    init(service: SendService, signingOrder: SigningOrder = .pinThenTap, kind: FlowKind = .send, initialDrawerID: String? = nil) {
        self.service = service
        self.signingOrder = signingOrder
        self.kind = kind
        if let initialDrawerID { selectedDrawerID = initialDrawerID }
    }

    var isMove: Bool { kind == .move }

    // MARK: Chargement

    func loadIfNeeded() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        if let waiting = service.pendingSend {
            // Un paiement signé attend encore son issue : on la vérifie au lieu de proposer un nouvel envoi.
            pending = waiting
            summary = SendSummary(waiting, network: context?.network ?? service.config.network)
            resumedPending = true
            await check()
            return
        }
        await load()
    }

    func load() async {
        loadPhase = .loading
        do {
            let context = try await service.fetchContext()
            self.context = context
            if !context.drawers.contains(where: { $0.id == selectedDrawerID }) {
                selectedDrawerID = context.drawers.first?.id ?? "main"
            }
            if isMove, destinationDrawer == nil || destinationDrawerID == selectedDrawerID {
                destinationDrawerID = defaultDestination(for: selectedDrawerID)
            }
            loadPhase = context.drawers.isEmpty ? .failed : .loaded
        } catch is CancellationError {
            // Chargement interrompu (écran quitté) : rien à faire.
        } catch {
            loadPhase = .failed
        }
    }

    // MARK: C1 · Destinataire

    var recents: [SendContact] { context?.recents ?? [] }

    /// Adresse vérifiée (format, somme de contrôle), puis comparée à ses propres tiroirs.
    var recipientState: RecipientState {
        switch StellarAddressParser.parse(addressText) {
        case nil:
            return .empty
        case .failure(let issue):
            return .invalid(issue)
        case .success(let recipient):
            if let own = context?.drawers.first(where: { $0.address == recipient.address }) {
                return .invalid(.ownDrawer(name: own.title, isMain: own.kind == .main))
            }
            return .valid(recipient)
        }
    }

    /// Le champ memo ID n'a de sens que pour une adresse G : une adresse M porte déjà son ID,
    /// et un contrat (C) n'en a pas.
    var acceptsMemoID: Bool {
        if case .valid(let recipient) = recipientState { return recipient.kind == .account }
        return false
    }

    var memoIDState: Result<UInt64, MemoIDIssue>? {
        acceptsMemoID ? StellarAddressParser.parseMemoID(memoText) : nil
    }

    /// Adresse réellement payée : l'éventuel memo ID est plié dans une adresse M.
    var resolvedRecipient: StellarRecipient? {
        guard case .valid(let recipient) = recipientState else { return nil }
        switch memoIDState {
        case nil:
            return recipient
        case .failure:
            return nil
        case .success(let memoID):
            return StellarAddressParser.folding(memoID: memoID, into: recipient)
        }
    }

    /// Nom du destinataire s'il vient des récents (« Maya »).
    var recipientName: String? { chosenContact?.name }

    var canContinueFromRecipient: Bool { resolvedRecipient != nil }

    func pasteAddress(_ text: String) {
        addressText = StellarAddressParser.clean(text)
    }

    /// Préremplissage : « Pay again », « Send back » (reçus) ou code QR scanné. Adresse et memo ID en C1, actif et
    /// montant pour C2 ; un montant que le pavé ne sait pas taper exactement est ignoré (jamais arrondi).
    func apply(_ prefill: SendPrefill) {
        pasteAddress(prefill.address)
        memoText = prefill.memoID.map(String.init) ?? ""
        if let prefilledAsset = prefill.asset { select(asset: prefilledAsset) }
        if let value = prefill.amount, value > 0, value == value.truncated(to: asset.maxFractionDigits) {
            setAmount(value)
        }
        prefillOrigin = prefill.origin
        prefilledAddress = addressText
    }

    /// D'où vient le préremplissage, tant que l'adresse n'a pas été changée.
    private var prefillOrigin: SendPrefill.Origin?
    private var prefilledAddress: String?

    /// « Send back » d'un paiement reçu, adresse inchangée : Chimpy prévient en C1 qu'un exchange peut ne pas le reconnaître.
    var isSendingBack: Bool { prefillOrigin == .sendBack && addressText == prefilledAddress }

    // MARK: C1 · Code QR

    /// Écran de la caméra (C1 « Scan QR »).
    var isScannerPresented = false
    /// Dernier code refusé, affiché sous le champ jusqu'à ce que l'adresse change.
    private(set) var scanIssue: ScanIssue?
    /// Réseau et USDC attendus d'un lien de paiement : ceux du service (le réseau de la session).
    var scanRules: ScanRules { ScanRules(config: service.config) }

    /// Code lu par la caméra : une adresse (ou un lien SEP-7) remplit C1, et C2 pour l'actif et le montant ; sinon, la
    /// raison du refus. Rien n'est envoyé : C2 et C4 restent à passer.
    func scanned(_ payload: String) {
        isScannerPresented = false
        switch ScannedCodeParser.parse(payload, rules: scanRules) {
        case .success(let prefill):
            apply(prefill)
            scanIssue = nil
        case .failure(let issue):
            scanIssue = issue
        }
    }

    func choose(_ contact: SendContact) {
        addressText = contact.address
        memoText = ""
        chosenContact = contact
        guard canContinueFromRecipient else { return }
        isAmountPresented = true
    }

    func continueFromRecipient() {
        guard canContinueFromRecipient else { return }
        isAmountPresented = true
    }

    // MARK: C2 · Montant et tiroir

    var drawers: [SendDrawer] { context?.drawers ?? [] }

    var selectedDrawer: SendDrawer? {
        drawers.first { $0.id == selectedDrawerID } ?? drawers.first
    }

    var canChooseDrawer: Bool { drawers.count > 1 }

    var available: Decimal { selectedDrawer?.balance(of: asset) ?? 0 }

    var amountIssue: AmountIssue? {
        guard let drawer = selectedDrawer, amount.value > available else { return nil }
        return .insufficient(drawer: drawer.title, available: asset.displayedWithCode(available))
    }

    var canReview: Bool {
        loadPhase == .loaded
            && hasDestination
            && selectedDrawer != nil
            && amount.value > 0
            && amountIssue == nil
    }

    /// Envoi : une adresse valide. Move : un tiroir d'arrivée différent du tiroir de départ.
    private var hasDestination: Bool {
        switch kind {
        case .send: resolvedRecipient != nil
        case .move: destinationDrawer != nil && destinationDrawer?.id != selectedDrawer?.id
        }
    }

    // MARK: E1 · Move : tiroir d'arrivée

    /// Tiroir d'arrivée d'un Move.
    var destinationDrawer: SendDrawer? {
        guard isMove, let destinationDrawerID else { return nil }
        return drawers.first { $0.id == destinationDrawerID }
    }

    /// Main → la première carte ; une carte → Main (comme la maquette E1 : « Main account » → « Jungle's wallet »).
    private func defaultDestination(for source: String) -> String? {
        source == "main" ? drawers.first { $0.id != "main" }?.id : drawers.first { $0.id == "main" }?.id
    }

    /// Solde du tiroir d'arrivée, puis après le Move s'il y a un montant valide (« 62.50 → 112.50 USDC »).
    var destinationBalanceLine: (before: String, after: String?) {
        let held = destinationDrawer?.balance(of: asset) ?? 0
        let value = amount.value
        guard value > 0, value <= available else { return (asset.displayedWithCode(held), nil) }
        return (asset.displayed(held), asset.displayedWithCode(held + value))
    }

    func showDestinationSheet() {
        guard isMove, drawers.count > 1 else { return }
        isDestinationSheetPresented = true
    }

    /// Choisir le tiroir d'arrivée ; si c'est le tiroir de départ, les deux s'échangent (jamais le même des deux côtés).
    func selectDestination(drawerID: String) {
        if drawerID == selectedDrawerID { selectedDrawerID = destinationDrawerID ?? selectedDrawerID }
        destinationDrawerID = drawerID
        isDestinationSheetPresented = false
    }

    /// ⇅ : départ et arrivée s'échangent. Le montant est gardé (le message dit s'il dépasse le nouveau solde).
    func swapDrawers() {
        guard isMove, let destination = destinationDrawerID else { return }
        destinationDrawerID = selectedDrawerID
        selectedDrawerID = destination
    }

    /// Solde du tiroir choisi, puis solde après l'envoi s'il y a un montant valide (« 720 → 695 USDC »).
    var balanceLine: (before: String, after: String?) {
        let value = amount.value
        guard value > 0, value <= available else { return (asset.displayedWithCode(available), nil) }
        return (asset.displayed(available), asset.displayedWithCode(available - value))
    }

    /// Équivalent en dollars pour un actif à prix variable (« ≈ $6.25 »), si un prix est connu.
    var usdEquivalent: String? {
        usdEquivalent(of: amount.value, asset: asset)
    }

    /// Équivalent en dollars du montant figé pour la vérification (C4).
    func usdEquivalent(of draft: SendDraft) -> String? {
        usdEquivalent(of: draft.amount, asset: draft.asset)
    }

    private func usdEquivalent(of value: Decimal, asset: SendAsset) -> String? {
        guard asset.hasVariablePrice, let price = context?.usdPrices[asset] else { return nil }
        let usd = (value * price).truncated(to: 2)
        return usd.formatted(.currency(code: "USD").presentation(.narrow))
    }

    func press(_ key: ChimpKeypadKey) {
        if !amount.apply(key, maxFractionDigits: asset.maxFractionDigits) {
            rejectedKeyCount += 1
        }
    }

    func isQuickAmountSelected(_ value: Decimal) -> Bool {
        !amount.isEmpty && amount.value == value
    }

    func setAmount(_ value: Decimal) {
        amount = AmountEntry(value, maxFractionDigits: asset.maxFractionDigits, minFractionDigits: asset == .usdc ? 2 : 0)
    }

    /// Tout le solde de l'actif dans ce tiroir. Rien à garder pour les frais (payés par ChimpDAO)
    /// ni pour une réserve (une adresse C n'en a pas) : à confirmer par Pamphile (DESIGN_NOTES §12).
    func setMax() {
        setAmount(available)
    }

    var isMaxSelected: Bool { available > 0 && !amount.isEmpty && amount.value == available.truncated(to: asset.maxFractionDigits) }

    func showDrawerSheet() {
        guard canChooseDrawer else { return }
        isDrawerSheetPresented = true
    }

    func select(drawerID: String) {
        if isMove, drawerID == destinationDrawerID { destinationDrawerID = selectedDrawerID }
        selectedDrawerID = drawerID
        isDrawerSheetPresented = false
    }

    func select(asset newAsset: SendAsset) {
        if newAsset != asset {
            asset = newAsset
            amount = amount.clamped(toFractionDigits: newAsset.maxFractionDigits)
        }
        isAssetSheetPresented = false
    }

    /// Fige le brouillon et ouvre la vérification (C4).
    func continueToReview() {
        guard canReview, let drawer = selectedDrawer, let network = context?.network else { return }
        switch kind {
        case .send:
            guard let recipient = resolvedRecipient else { return }
            draft = SendDraft(
                recipient: recipient, recipientName: recipientName, drawer: drawer,
                asset: asset, amount: amount.value, network: network
            )
        case .move:
            // L'adresse du tiroir d'arrivée, vérifiée comme une adresse collée (somme de contrôle, forme canonique).
            guard let destination = destinationDrawer,
                  case .success(let recipient) = StellarAddressParser.parse(destination.address) else { return }
            draft = SendDraft(
                recipient: recipient, recipientName: destination.title, drawer: drawer,
                asset: asset, amount: amount.value, network: network, destination: destination
            )
        }
        isReviewPresented = true
    }

    // MARK: C4 → C5 / C6 · Signature

    /// Rien ne doit interrompre ces étapes : retour par glissement, fermeture des feuilles et bouton retour bloqués.
    var isSigningLocked: Bool {
        switch signingStage {
        case .preparing, .scanning, .sending, .checking, .finished: true
        case .idle, .choosingApprover, .enteringPin, .waitingForTap, .wrongCard: false
        }
    }

    /// Feuille de signature (PIN ou tap) affichée.
    var isSigningSheetPresented: Bool {
        switch signingStage {
        case .choosingApprover, .enteringPin, .waitingForTap, .scanning: true
        case .idle, .preparing, .sending, .checking, .finished, .wrongCard: false
        }
    }

    /// Écran d'état (envoi en cours, C9, issue incertaine) à la place de la vérification.
    var showsStatus: Bool {
        switch signingStage {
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
        switch signingStage {
        case .enteringPin: .pin
        case .waitingForTap(let step), .scanning(let step): step
        case .idle, .preparing, .choosingApprover, .sending, .checking, .finished, .wrongCard: nil
        }
    }

    /// « Looks good » : prépare l'envoi (réseau, avant toute session NFC). Un Main qui a des cartes et des passkeys
    /// demande d'abord laquelle approuve ; un Main qui n'a que des passkeys ouvre la feuille des passkeys une fois prêt.
    /// Avec une carte, si le PIN vient d'abord, son pavé s'ouvre tout de suite et la préparation se fait pendant la
    /// saisie ; sinon le scan démarre dès qu'elle est prête.
    /// Ignoré si une signature est déjà en cours : impossible d'envoyer deux fois.
    func confirmReview() {
        guard signingStage == .idle, let draft else { return }
        signingErrorMessage = nil
        technicalDetails = nil
        let task = Task { try await service.prepare(draft) }
        preparation = task
        approvesWithPasskey = draft.drawer.approval == .passkey
        switch draft.drawer.approval {
        case .choice: signingStage = .choosingApprover
        case .card where signingSteps.first == .pin: beginSigning()
        case .card, .passkey: signingStage = .preparing
        }
        Task {
            do {
                let ready = try await task.value
                guard preparation == task else { return }
                prepared = ready
                preparation = nil
                if signingStage == .preparing { approvesWithPasskey ? approveWithPasskey() : beginSigning() }
            } catch {
                // Annulée par « Cancel » : `cancelSigning` a déjà tout remis à zéro.
                guard preparation == task else { return }
                preparation = nil
                pin = ""
                pinState = .entering
                cardCheck = nil
                tapProblem = nil
                // Retour à la vérification : la feuille « Getting ready » disparaît en même temps, sans attendre la tâche
                // du scan (course visible dans les tests en Release, 2026-11-06).
                isGettingReady = false
                signingStage = .idle
                signingErrorMessage = Self.preparationMessage(for: error, drawer: draft.drawer)
                technicalDetails = Self.details(error)
            }
        }
    }

    /// « A card » : la suite habituelle (PIN, tap), la préparation continue derrière.
    func chooseCard() {
        guard signingStage == .choosingApprover else { return }
        if prepared != nil || signingSteps.first == .pin {
            beginSigning()
        } else {
            signingStage = .preparing
        }
    }

    /// « A passkey » : la feuille du système dès que l'envoi est prêt.
    func choosePasskey() {
        guard signingStage == .choosingApprover else { return }
        approvesWithPasskey = true
        if prepared != nil {
            approveWithPasskey()
        } else {
            signingStage = .preparing
        }
    }

    /// Autorisation refaite si elle arrive à expiration, puis la feuille des passkeys, puis l'envoi. Annulée : retour à
    /// la vérification, sans message ; rien n'est parti.
    private func approveWithPasskey() {
        guard let current = prepared, let draft else { return }
        signingStage = .preparing
        Task {
            do {
                let fresh = try await service.refreshedIfNeeded(current)
                prepared = fresh
                let signed = try await service.signWithPasskey(fresh)
                self.signed = signed
                await send(signed)
            } catch {
                prepared = nil
                signingStage = .idle
                if let error = error as? PasskeyError {
                    guard error.fault != .cancelled else { return }
                    signingErrorMessage = PasskeyChangeModel.message(for: error, signing: true)
                } else {
                    signingErrorMessage = Self.preparationMessage(for: error, drawer: draft.drawer)
                }
                technicalDetails = Self.details(error)
            }
        }
    }

    private func beginSigning() {
        pin = ""
        pinState = .entering
        cardCheck = nil
        tapProblem = nil
        switch signingSteps.first {
        case .pin: signingStage = .enteringPin
        case .tapToRead: autoScan(.tapToRead)
        case .tapToSign, nil: autoScan(.tapToSign)
        }
    }

    /// PIN complet : le tap qui signe démarre tout seul. Le PIN n'est envoyé à la carte que pendant ce tap.
    func pinEntered(_ value: String) {
        guard signingStage == .enteringPin, value.count == pinLength else { return }
        pin = value
        tapProblem = nil
        autoScan(.tapToSign)
    }

    /// La fenêtre NFC d'iOS s'ouvre sans « Scan my card » (après le PIN, « Looks good » ou « Try again »). La feuille du
    /// tap reste derrière : elle sert à retaper après une annulation ou un échec.
    private func autoScan(_ step: SigningStep) {
        signingStage = .waitingForTap(step)
        startScan(after: AutoScan.pause)
    }

    /// « Scan my card » : ouvre la session NFC. Avant le tap qui signe, l'autorisation est refaite si elle arrive à
    /// expiration (réseau, avant la session NFC).
    func scanCard() {
        startScan(after: .zero)
    }

    private func startScan(after pause: Duration) {
        guard case .waitingForTap(let step) = signingStage, prepared != nil || preparation != nil else { return }
        signingStage = .scanning(step)
        isGettingReady = true
        tapProblem = nil
        Task {
            if pause > .zero { try? await Task.sleep(for: pause) }
            // PIN tapé plus vite que le réseau : on attend la préparation. Ratée, `confirmReview` revient à la vérification.
            guard let current = await readyPrepared() else {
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
                        signingStage = .enteringPin
                    }
                case .tapToSign, .pin:
                    let signed = try await service.sign(fresh, pin: pinForSigning, onlyCard: cardCheck?.publicKey)
                    pin = ""
                    self.signed = signed
                    await send(signed)
                }
            } catch {
                isGettingReady = false
                handleTapError(error, step: step)
            }
        }
    }

    /// Échec **avant** toute signature : rien n'est parti. Annulation : retour à la feuille, sans message.
    /// Le PIN n'est effacé que s'il est en cause ; sinon il reste en mémoire pour retaper (« PIN ready »), et il sera
    /// effacé à la signature ou à l'annulation.
    private func handleTapError(_ error: Error, step: SigningStep) {
        switch error {
        case ChipError.cancelled:
            signingStage = .waitingForTap(step)
        case ChipError.wrongPIN(let retriesLeft):
            pin = ""
            pinState = .wrong(triesLeft: retriesLeft)
            signingStage = .enteringPin
        case ChipError.pinLocked:
            pin = ""
            pinState = .blocked
            signingStage = .enteringPin
        case ChipError.pinRequired:
            // La carte a un PIN que l'app ne pensait pas nécessaire : on le demande, puis on retape.
            pin = ""
            pinState = .entering
            signingStage = .enteringPin
        case ChipError.cardNotAccepted(let tapped):
            // C7 : rien n'a été envoyé à cette carte après la lecture de sa clé (ni PIN, ni signature).
            technicalDetails = Self.details(error)
            signingStage = .wrongCard(wrongCard(tapped: tapped), retry: step == .tapToRead ? .tapToRead : .tapToSign)
        default:
            tapProblem = Self.tapProblem(for: error)
            technicalDetails = Self.details(error)
            signingStage = .waitingForTap(step == .tapToRead ? .tapToRead : .tapToSign)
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
        guard case .wrongCard(_, let retry) = signingStage else { return }
        autoScan(retry)
    }

    /// PIN à envoyer : seulement si la carte en a un.
    private var pinForSigning: String? {
        let cardUsesPin = cardCheck?.usesPin ?? draft?.drawer.usesPin ?? false
        return cardUsesPin && !pin.isEmpty ? pin : nil
    }

    /// L'envoi préparé, ou la préparation encore en cours ; `nil` si elle a échoué ou a été annulée.
    private func readyPrepared() async -> PreparedSend? {
        if let prepared { return prepared }
        return try? await preparation?.value
    }

    /// « Cancel » ou feuille fermée : retour à la vérification, rien n'a été signé. Impossible pendant un scan.
    func cancelSigning() {
        switch signingStage {
        case .choosingApprover, .enteringPin, .waitingForTap, .wrongCard:
            preparation?.cancel()
            preparation = nil
            pin = ""
            pinState = .entering
            cardCheck = nil
            prepared = nil
            tapProblem = nil
            isGettingReady = false
            signingStage = .idle
        case .idle, .preparing, .scanning, .sending, .checking, .finished:
            break
        }
    }

    // MARK: Envoi et issue (étape C)

    /// Après la signature : envoi, puis C9 ; sinon l'issue est vérifiée (`check`), jamais devinée.
    private func send(_ signed: SignedSend) async {
        let draft = signed.prepared.draft
        summary = SendSummary(draft)
        signingStage = .sending(.checking)
        func waiting(_ trace: PaymentTrace) -> PendingSend {
            PendingSend(
                trace: trace, recipient: draft.recipient.address, recipientName: draft.recipientName,
                drawerTitle: draft.drawer.title, asset: draft.asset.rawValue, amount: draft.amount, signedAt: .now
            )
        }
        // Revue de sécurité F7 : gardée dès le retour de la carte, avant l'envoi (effacée par `finish`).
        if let trace = try? service.trace(for: signed) { keepPending(waiting(trace)) }
        do {
            let receipt = try await service.submit(signed) { [weak self] progress in
                self?.signingStage = .sending(progress)
            }
            finish(with: .sent(receipt))
        } catch {
            technicalDetails = Self.details(error)
            failureReason = SendFailureReason(error)
            guard let failure = error as? PaymentFailure else {
                // Ne devrait pas arriver (le service rend toujours une trace) : on ne conclut rien.
                signingStage = .finished(.undetermined)
                return
            }
            keepPending(waiting(failure.trace))
            await check()
        }
    }

    /// L'opération en attente, en mémoire et sur le téléphone ; un échec d'écriture est dit (« ne réessayez pas avant
    /// d'avoir vérifié »).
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
        switch signingStage {
        case .finished(.notConfirmed), .finished(.undetermined):
            Task { await check() }
        default:
            break
        }
    }

    private func check() async {
        guard let pending else { return }
        waitTask?.cancel()
        signingStage = .checking
        do {
            switch try await service.check(pending.trace) {
            case .sent(let hash):
                let receipt = SendReceipt(
                    summary: summary ?? SendSummary(pending, network: context?.network ?? service.config.network),
                    transactionHash: hash, sentAt: pending.signedAt, explorerURL: service.explorerURL(transactionHash: hash)
                )
                finish(with: .sent(receipt))
            case .pending:
                signingStage = .finished(.notConfirmed)
            case .waiting(_, let end):
                signingStage = .finished(.waiting(until: end))
                scheduleCheck(at: end)
            case .nothingSent:
                finish(with: .nothingSent)
            case .undetermined(let reason):
                technicalDetails = [technicalDetails, reason].compactMap { $0 }.joined(separator: "\n")
                signingStage = .finished(.undetermined)
            }
        } catch {
            // La vérification elle-même a échoué (réseau) : on ne conclut rien.
            technicalDetails = Self.details(error)
            signingStage = .finished(.undetermined)
        }
    }

    /// Revérifie tout seul quand l'autorisation a expiré. L'heure affichée est une estimation : si le ledger n'est
    /// pas encore fermé, la vérification redonne une nouvelle heure.
    private func scheduleCheck(at end: Date) {
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            let delay = max(0, end.timeIntervalSinceNow) + 1
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            // Ne pas se laisser annuler par `check`, qui annule l'attente en cours : c'est elle qui l'appelle.
            waitTask = nil
            await check()
        }
    }

    /// Issue certaine : le paiement en attente est effacé du téléphone.
    private func finish(with outcome: SendOutcome) {
        waitTask?.cancel()
        pending = nil
        try? service.setPendingSend(nil)
        signingStage = .finished(outcome)
    }

    /// Page de la transaction dans l'explorateur (reçu, issue incertaine), si un hash est connu.
    var explorerURL: URL? {
        if case .finished(.sent(let receipt)) = signingStage { return receipt.explorerURL }
        return pending?.trace.transactionHash.flatMap(service.explorerURL(transactionHash:))
    }

    /// Revue de sécurité F3, partie 2 (décision de Pamphile du 2026-10-19) : tant que l'autorisation signée n'a pas
    /// expiré (« Not sent », `waiting`), « Try again » la renvoie **telle quelle** dans une nouvelle transaction, sans
    /// nouvelle signature. Même nonce : quoi qu'il arrive à la première (retenue par un serveur, envoyée plus tard), une
    /// seule des deux peut s'exécuter. Seulement si elle est encore en mémoire : après un redémarrage de l'app, on attend
    /// son expiration (une nouvelle signature n'est demandée qu'après « Nothing was sent », expiration confirmée).
    var canResend: Bool {
        guard case .finished(.waiting) = signingStage else { return false }
        return signed != nil
    }

    func resend() {
        guard canResend, let signed else { return }
        waitTask?.cancel()
        technicalDetails = nil
        failureReason = nil
        Task { await send(signed) }
    }

    /// « Try again » après « Nothing was sent » (certain) : retour à la vérification, avec le même brouillon.
    var canTryAgain: Bool {
        signingStage == .finished(.nothingSent) && draft != nil && !resumedPending
    }

    func tryAgain() {
        guard canTryAgain else { return }
        prepared = nil
        signed = nil
        technicalDetails = nil
        failureReason = nil
        summary = nil
        signingStage = .idle
    }

    /// Fin du parcours : retour au Wallet. Un paiement en attente reste enregistré (Envoyer le rouvrira).
    func finish() {
        waitTask?.cancel()
        onExit?()
    }

    // MARK: « Pay again » depuis le reçu de C9

    /// Envoi refait depuis le reçu : la coque repart d'un parcours neuf, prérempli (`SendFlowRoot`).
    var onSendAgain: ((SendPrefill) -> Void)?

    /// Ce que « Pay again » préremplit après un envoi réussi : la même adresse (le memo ID est dans l'adresse M),
    /// le même actif, le même montant. Jamais pour un Move.
    var sendAgainPrefill: SendPrefill? {
        guard !isMove, case .finished(.sent(let receipt)) = signingStage else { return nil }
        let summary = receipt.summary
        return SendPrefill(address: summary.recipientAddress, asset: summary.asset, amount: summary.amount, origin: .payAgain)
    }

    /// Le bouton du reçu de C9 : seul « Pay again » relance Envoyer ; toute autre action est ignorée ici.
    func receiptAgain(_ again: ReceiptAgain) {
        guard case .payAgain = again else { return }
        sendAgain()
    }

    /// Ferme le reçu, puis repart d'un parcours neuf prérempli (C1, C2 et C4 à refaire).
    func sendAgain() {
        guard let prefill = sendAgainPrefill else { return }
        isReceiptPresented = false
        Task { @MainActor [weak self] in
            // Laisse la feuille se fermer avant de remplacer le parcours.
            try? await Task.sleep(for: .milliseconds(350))
            self?.onSendAgain?(prefill)
        }
    }

    // MARK: Messages

    static func details(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    /// Préparation ratée (avant la carte) : rien n'a été signé.
    static func preparationMessage(for error: Error, drawer: SendDrawer) -> String {
        switch error {
        case PaymentClient.PaymentError.insufficientBalance:
            String(localized: "Not enough in \(drawer.title). Nothing was sent.")
        default:
            String(localized: "Couldn't get ready to send. Nothing was sent. Check your connection and try again.")
        }
    }

    /// Tap raté, avant toute signature : le genre de problème (le texte est choisi par la vue).
    static func tapProblem(for error: Error) -> TapProblem {
        switch error {
        case let chip as ChipError: .card(AccountSetupModel.problemKind(for: chip))
        default: .network
        }
    }
}

/// Pourquoi un envoi n'est pas passé, **après** la signature (l'autorisation a pu sortir du téléphone : on attend
/// quand même son expiration avant de dire « Nothing was sent »).
enum SendFailureReason: Equatable {
    /// Stellar injoignable (réseau, RPC).
    case network
    /// Serveur de frais occupé ou en panne.
    case feeHelperBusy
    /// Serveur de frais qui refuse.
    case feeHelperRefused
    /// Aucun `recovery_id` accepté : la signature de la carte ne correspond pas.
    case signatureRejected
    /// Refus de Stellar (simulation, envoi ou transaction échouée).
    case refused

    init?(_ error: Error) {
        let underlying = (error as? PaymentFailure)?.underlying ?? error
        switch underlying {
        case FeeSignerError.busy, FeeSignerError.unavailable: self = .feeHelperBusy
        case is FeeSignerError: self = .feeHelperRefused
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
    /// Erreur NFC ou de la carte : messages de Chimpy de l'onboarding (DESIGN_NOTES §11.2).
    case card(OnboardingProblem.Kind)
    /// Préparation refaite juste avant le tap, ratée (réseau).
    case network
}

/// Issue d'un envoi, une fois la carte passée.
enum SendOutcome: Equatable {
    /// Confirmé sur la chaîne (C9).
    case sent(SendReceipt)
    /// Envoyé, pas encore confirmé : « Check again », jamais « Send again ».
    case notConfirmed
    /// Pas parti, mais l'autorisation signée peut encore servir jusqu'à l'heure dite : « Not sent. Please wait until
    /// {heure} before trying again », sans bouton pour renvoyer ; revérifié tout seul à la fin.
    case waiting(until: Date)
    /// Certain : rien n'est parti (l'autorisation a expiré sans servir).
    case nothingSent
    /// Impossible de trancher pour l'instant.
    case undetermined
}

/// Ordre du PIN et du tap (DESIGN_NOTES §12, question 1 : à trancher après un test avec une vraie carte).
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

/// Où en est la signature.
enum SigningStage: Equatable {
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

    /// Sur la vérification (C4).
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
    /// Signé par la carte, envoi en cours (« Sending… »).
    case sending(PaymentProgress)
    /// C7 : la carte tapée ne peut pas signer ce paiement ; rien n'a été envoyé. `retry` : le tap à refaire.
    case wrongCard(WrongCard, retry: SigningStep)
    /// Vérification de l'issue (« Check again »).
    case checking
    /// Issue connue ou affichée (C9, incertaine, rien n'est parti).
    case finished(SendOutcome)
}
