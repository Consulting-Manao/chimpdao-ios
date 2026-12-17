import Foundation
import Observation

/// ViewModel du parcours Envoyer (C1 → C9), partagé par tous ses écrans : destinataire, tiroir source,
/// actif, montant, puis (étapes B et C) vérification, signature et envoi.
///
/// **Move** (E1, E2) : le même parcours, sans C1. Déplacer de l'argent entre ses tiroirs est un `SAC.transfer` comme un
/// envoi, vers l'adresse d'un de ses tiroirs (`moveFunds` du terminal) : même préparation (Pocket :
/// seulement sa carte ; Main : n'importe quelle carte), mêmes feuilles et issues.
///
/// Ne fait aucun calcul crypto et ne connaît que le protocole `SendService`. La vérification des adresses
/// passe par `StellarAddressParser` (SDK Stellar).
@Observable
final class SendFlowModel: SigningFlowModel<SendDraft, PreparedSend, SignedSend, SendReceipt> {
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

    let kind: FlowKind

    /// Message si la préparation a échoué (rien n'a été envoyé), sous « Looks good ».
    private(set) var signingErrorMessage: String?
    var isReceiptPresented = false

    private let service: any SendService

    /// `initialDrawerID` : tiroir « From » choisi d'avance (Send ou Move depuis la page d'un tiroir, B2 et B3) ; Main sinon.
    init(
        service: some SendService, signingOrder: SigningOrder = .pinThenTap, kind: FlowKind = .send, initialDrawerID: String? = nil,
        timing: FlowTiming = FlowTiming()
    ) {
        self.service = service
        self.kind = kind
        super.init(service: service, signingOrder: signingOrder, timing: timing)
        if let initialDrawerID { selectedDrawerID = initialDrawerID }
    }

    var isMove: Bool { kind == .move }

    // MARK: Chargement

    override func load() async {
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
        prefillSendsBack = prefill.isSendBack
        prefilledAddress = addressText
    }

    private var prefillSendsBack = false
    private var prefilledAddress: String?

    /// « Send back » d'un paiement reçu, adresse inchangée : Chimpy prévient en C1 qu'un exchange peut ne pas le reconnaître.
    var isSendingBack: Bool { prefillSendsBack && addressText == prefilledAddress }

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
    /// ni pour une réserve (une adresse C n'en a pas) : à confirmer par Pamphile.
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

    // MARK: C4 → C5 / C6 · Signature, envoi et issue (`SigningFlowModel`)

    /// Ce qui a été signé, pour les écrans d'après (envoi, C9, reçu, issue incertaine), y compris un paiement en attente
    /// sur lequel Envoyer s'est rouvert.
    var summary: SendSummary? {
        signed.map { SendSummary($0.prepared.draft) } ?? resumed.map { SendSummary($0, network: service.config.network) }
    }

    override func confirmReview() {
        guard stage == .idle, draft != nil else { return }
        signingErrorMessage = nil
        super.confirmReview()
    }

    override func record(_ signed: SignedSend, trace: PaymentTrace) -> PendingSend {
        let draft = signed.prepared.draft
        return PendingSend(
            trace: trace, recipient: draft.recipient.address, recipientName: draft.recipientName,
            drawerTitle: draft.drawer.title, asset: draft.asset.rawValue, amount: draft.amount, signedAt: .now
        )
    }

    override func receipt(for pending: PendingSend, transactionHash: String) -> SendReceipt? {
        summary.map {
            SendReceipt(summary: $0, transactionHash: transactionHash, sentAt: pending.signedAt, explorerURL: service.explorerURL(transactionHash: transactionHash))
        }
    }

    override func preparationFailed(_ error: Error) async {
        guard let draft else { return }
        signingErrorMessage = Self.preparationMessage(for: error, drawer: draft.drawer)
    }

    // MARK: « Pay again » depuis le reçu de C9

    /// Envoi refait depuis le reçu : la coque repart d'un parcours neuf, prérempli (`SendFlowRoot`).
    var onSendAgain: ((SendPrefill) -> Void)?

    /// Ce que « Pay again » préremplit après un envoi réussi : la même adresse (le memo ID est dans l'adresse M),
    /// le même actif, le même montant. Jamais pour un Move.
    var sendAgainPrefill: SendPrefill? {
        guard !isMove, case .finished(.sent(let receipt)) = stage else { return nil }
        let summary = receipt.summary
        return SendPrefill(address: summary.recipientAddress, asset: summary.asset, amount: summary.amount)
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

    /// Préparation ratée (avant la carte) : rien n'a été signé.
    static func preparationMessage(for error: Error, drawer: SendDrawer) -> String {
        if let wording = FeeAccountError.wording(error) { return wording }
        return switch error {
        case let error as PasskeyError: error.approvalMessage
        case PaymentClient.PaymentError.insufficientBalance:
            String(localized: "Not enough in \(drawer.title). Nothing was sent.")
        case let error as PaymentClient.PaymentError where error != .balanceUnknown:
            "\(error.localizedDescription) Nothing was sent."
        default:
            String(localized: "Couldn't get ready to send. Nothing was sent. Check your connection and try again.")
        }
    }
}
