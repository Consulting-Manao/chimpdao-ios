import Foundation
import Observation

/// ViewModel du parcours du vault (F3 à F5 pour mettre, F7 pour retirer, F8 pour les issues incertaines ; D1) : tiroir,
/// montant, devis, vérification, PIN et tap, et les mêmes états d'envoi qu'Envoyer et Swap.
///
/// La signature et l'issue sont celles d'Envoyer et de Swap (`SigningFlowModel`) : « Nothing was moved » seulement
/// quand c'est certain.
///
/// Affichage : des quantités d'actif seulement, aucun taux promis (décision de Barth du 2026-10-15). Ne fait aucun calcul
/// crypto et ne connaît que le protocole `VaultService`.
@Observable
final class VaultFlowModel: SigningFlowModel<VaultDraft, PreparedVault, SignedVault, VaultReceipt> {
    enum LoadPhase: Equatable {
        case loading
        case loaded
        /// F3b : le vault ne répond pas.
        case unavailable
        case failed
    }

    enum QuoteState: Equatable {
        case idle
        case loading
        case quoted(VaultQuote)
        case failed(QuoteIssue)
    }

    enum QuoteIssue: Equatable {
        case vaultUnavailable
        /// Une valeur lue n'est pas vraisemblable : rien n'est affiché comme un montant.
        case implausible
        case amountTooSmall
        case network
    }

    enum AmountIssue: Equatable {
        /// Mettre : pas assez de l'actif dans le tiroir (F3a).
        case insufficient(drawer: String, available: Decimal, asset: SendAsset)
        /// Retirer : plus que la position (« All » pour tout retirer).
        case moreThanPosition(available: Decimal, asset: SendAsset)
        /// Prêt : plus que ce que le marché laisse sortir maintenant (le reste est prêté).
        case moreThanAvailableNow(available: Decimal, asset: SendAsset)

        var isAvailableNow: Bool {
            if case .moreThanAvailableNow = self { true } else { false }
        }
    }

    /// Le montant a bougé entre la vérification et la signature (comme E4p) : rien n'a été signé. L'ancien montant (le
    /// minimum d'un retrait, ou les parts attendues d'un dépôt), et le nouveau brouillon dès qu'il est arrivé.
    struct AmountMoved: Equatable {
        let old: Decimal
        var newDraft: VaultDraft?
        var failed = false
    }

    /// Préparation ratée (avant la carte) : rien n'a été signé.
    enum PreparationIssue: Equatable {
        /// Le vault rendrait moins que le minimum affiché : nouveau devis, vérification à refaire.
        case priceMoved
        case insufficientBalance
        case notEnoughShares
        case notEnoughLiquidity
        case vaultUnavailable
        case implausible
        /// Prêt : le marché n'accepte plus de dépôt (plafond).
        case capReached
        /// La passkey n'a pas approuvé : la phrase à montrer.
        case passkey(String)
        case other
    }

    // MARK: État

    let action: VaultAction
    private(set) var loadPhase: LoadPhase = .loading
    private(set) var context: VaultContext?
    private(set) var selectedDrawerID = "main"
    private(set) var amount = AmountEntry()
    /// Retirer : « All » (toutes les parts).
    private(set) var withdrawAll = false
    /// Mettre : l'actif choisi parmi `payingOptions` ; `nil` = le premier proposé.
    private(set) var chosenPaying: SendAsset?
    private(set) var rejectedKeyCount = 0
    private(set) var quoteState: QuoteState = .idle

    var isReviewPresented = false
    var isDrawerSheetPresented = false
    private(set) var preparationIssue: PreparationIssue?
    /// Le vault a bougé : un nouveau devis remplace le brouillon dès qu'il arrive (vérification complète à refaire).
    private(set) var isRefreshingQuote = false
    /// Écran « le montant a bougé », par-dessus la vérification.
    private(set) var amountMoved: AmountMoved?
    private var quoteTask: Task<Void, Never>?

    private let service: any VaultService

    init(
        service: some VaultService,
        action: VaultAction,
        signingOrder: SigningOrder = .pinThenTap,
        initialDrawerID: String? = nil,
        timing: FlowTiming = FlowTiming()
    ) {
        self.service = service
        self.action = action
        hasChosenDrawer = initialDrawerID != nil
        super.init(service: service, signingOrder: signingOrder, timing: timing)
        if let initialDrawerID { selectedDrawerID = initialDrawerID }
    }

    private var hasChosenDrawer: Bool

    // MARK: Chargement

    override func load() async {
        loadPhase = .loading
        do {
            let context = try await service.fetchContext()
            self.context = context
            if action == .withdraw, !hasChosenDrawer || context.holding(drawerID: selectedDrawerID) == nil {
                // Retirer : depuis le tiroir qui détient la position.
                selectedDrawerID = context.holdings.first?.drawerID ?? selectedDrawerID
            }
            if !context.drawers.contains(where: { $0.id == selectedDrawerID }) {
                selectedDrawerID = context.drawers.first?.id ?? "main"
            }
            loadPhase = context.drawers.isEmpty ? .failed : .loaded
        } catch is CancellationError {
        } catch VaultServiceError.vaultUnavailable {
            loadPhase = .unavailable
        } catch {
            technicalDetails = error.technicalDetails
            loadPhase = .failed
        }
    }

    // MARK: F3c · Une autre opération attend son issue

    /// « Check again » : vérifie l'opération en attente. Issue certaine : le vault redevient possible.
    func checkPendingPayment() async {
        if await clearBlockingPayment(), context == nil { await load() }
    }

    // MARK: F3 / F7 · Tiroir et montant

    var drawers: [SendDrawer] {
        guard let context else { return [] }
        // Retirer : seulement les tiroirs qui détiennent une position qu'on peut déplacer.
        return action == .deposit ? context.drawers : context.drawers.filter { context.holding(drawerID: $0.id)?.condition == .movable }
    }

    /// Un lieu à montant exact (prêt XOXNO, vault Sentora) plutôt qu'un vault à parts.
    var isLending: Bool { context?.vault.kind == .lending }

    /// Le pot de ce lieu (logo et nom).
    var mark: ChimpPotProtocol { context?.vault.mark ?? .defindex }

    /// Prêt, retrait : ce que la position peut retirer maintenant (calculé avant de proposer quoi que ce soit).
    var withdrawableNow: Decimal? {
        guard isLending, action == .withdraw, let market = context?.vault.withdrawableNow else { return nil }
        return min(available, market)
    }

    /// Prêt : le nombre de positions déplaçables du tiroir choisi (chaque dépôt en ouvre une) ; un retrait vise la plus grosse.
    var movablePositionCount: Int {
        guard let drawer = selectedDrawer else { return 0 }
        return context?.holdings.filter { $0.drawerID == drawer.id && $0.condition == .movable }.count ?? 0
    }

    /// Prêt : XOXNO refuse ce mouvement en ce moment (gel, pause, plafond).
    var isBlockedByMarket: Bool {
        guard isLending, let vault = context?.vault else { return false }
        return action == .deposit ? vault.depositsBlocked : vault.withdrawalsBlocked
    }

    var selectedDrawer: SendDrawer? { drawers.first { $0.id == selectedDrawerID } ?? drawers.first }
    var holding: VaultHolding? { selectedDrawer.flatMap { context?.holding(drawerID: $0.id) } }
    var asset: SendAsset { chosenVault?.asset ?? .xlm }

    /// Mettre : les actifs qu'on peut donner (Solv : USDC ou SolvBTC) ; vide quand seul l'actif du vault entre.
    var payingOptions: [SendAsset] { action == .deposit ? context?.vault.depositAssets ?? [] : [] }

    /// Le lieu tel qu'il sera signé : payé dans l'actif choisi.
    var chosenVault: VaultInfo? {
        guard let vault = context?.vault else { return nil }
        guard let paying = chosenPaying ?? payingOptions.first, payingOptions.contains(paying) else { return vault }
        return vault.paying(paying)
    }

    /// Mettre : l'actif donné change (USDC ↔ SolvBTC) ; le montant garde ce que le nouvel actif accepte.
    func choosePaying(_ paying: SendAsset) {
        guard payingOptions.contains(paying), paying != asset else { return }
        chosenPaying = paying
        amount = amount.clamped(toFractionDigits: paying.maxFractionDigits)
        withdrawAll = false
        amountChanged()
    }
    var canChooseDrawer: Bool { drawers.count > 1 }

    /// Mettre : le solde de l'actif dans le tiroir. Retirer : la valeur de la position.
    var available: Decimal {
        switch action {
        case .deposit: selectedDrawer?.balance(of: asset) ?? 0
        case .withdraw: holding?.value ?? 0
        }
    }

    var amountIssue: AmountIssue? {
        if action == .withdraw {
            // Ce que le vault peut rendre tout de suite n'est connu qu'au refus du contrat (`#114`, `#128`) : la stratégie
            // peut récupérer une partie de ce qui est prêté sur Blend. Voir `PreparationIssue.notEnoughLiquidity`.
            if !withdrawAll, amount.value > available { return .moreThanPosition(available: available, asset: asset) }
            if let now = withdrawableNow, amount.value > now {
                return .moreThanAvailableNow(available: now, asset: asset)
            }
            return nil
        }
        guard !withdrawAll, amount.value > available, let drawer = selectedDrawer else { return nil }
        return .insufficient(drawer: drawer.title, available: available, asset: asset)
    }

    /// « Take out {X} XLM » : ce que le vault peut rendre tout de suite, à la place du montant demandé.
    func takeOutAvailableNow() {
        guard action == .withdraw, let now = context?.vault.availableNow, now > 0 else { return }
        isReviewPresented = false
        setAmount(min(now, available).truncated(to: 7))
    }

    var currentQuote: VaultQuote? {
        guard case .quoted(let quote) = quoteState, quote.all == withdrawAll, withdrawAll || quote.amount == amount.value else { return nil }
        return quote
    }

    var canReview: Bool {
        loadPhase == .loaded && selectedDrawer != nil && (amount.value > 0 || withdrawAll) && amountIssue == nil
            && currentQuote != nil && !blockedByPendingPayment && !isBlockedByMarket
    }

    func press(_ key: ChimpKeypadKey) {
        if amount.apply(key, maxFractionDigits: asset.maxFractionDigits) {
            withdrawAll = false
            amountChanged()
        } else {
            rejectedKeyCount += 1
        }
    }

    func setAmount(_ value: Decimal) {
        amount = AmountEntry(value, maxFractionDigits: asset.maxFractionDigits, minFractionDigits: 0)
        withdrawAll = false
        amountChanged()
    }

    /// Mettre : tout le solde (les frais sont payés par ChimpDAO). Retirer : « All », toutes les parts.
    func setMax() {
        switch action {
        case .deposit:
            setAmount(available)
        case .withdraw:
            // Prêt : « All » seulement si toute la position peut sortir maintenant ; sinon, le plus qui peut sortir.
            if let now = withdrawableNow, now < available {
                setAmount(now.truncated(to: 7))
                return
            }
            amount = AmountEntry(available.truncated(to: 2), maxFractionDigits: asset.maxFractionDigits, minFractionDigits: 0)
            withdrawAll = true
            amountChanged()
        }
    }

    func showDrawerSheet() {
        guard canChooseDrawer else { return }
        isDrawerSheetPresented = true
    }

    func select(drawerID: String) {
        selectedDrawerID = drawerID
        isDrawerSheetPresented = false
        amountChanged()
    }

    // MARK: Devis

    private func amountChanged() {
        quoteTask?.cancel()
        guard amount.value > 0 || withdrawAll else {
            quoteState = .idle
            return
        }
        quoteState = .loading
        let debounce = timing.quoteDebounce
        quoteTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
                guard !Task.isCancelled else { return }
            }
            await self?.refreshQuote()
        }
    }

    func refreshQuote() async {
        let (value, all, drawerID, paying) = (amount.value, withdrawAll, selectedDrawerID, asset)
        guard let drawer = selectedDrawer, value > 0 || all else {
            quoteState = .idle
            return
        }
        quoteState = .loading
        do {
            let quote = action == .deposit
                ? try await service.depositQuote(drawer: drawer, amount: value, paying: paying)
                : try await service.withdrawQuote(drawer: drawer, amount: value, all: all)
            guard value == amount.value, all == withdrawAll, drawerID == selectedDrawerID, paying == asset else { return }
            quoteState = .quoted(quote)
        } catch is CancellationError {
        } catch {
            guard value == amount.value, all == withdrawAll, drawerID == selectedDrawerID, paying == asset else { return }
            technicalDetails = error.technicalDetails
            quoteState = .failed(Self.quoteIssue(for: error))
        }
    }

    static func quoteIssue(for error: Error) -> QuoteIssue {
        switch error {
        case VaultServiceError.vaultUnavailable, YieldError.vaultUnavailable: .vaultUnavailable
        case YieldError.implausibleValue: .implausible
        case YieldError.amountTooSmall: .amountTooSmall
        default: .network
        }
    }

    func continueToReview() {
        guard canReview, let drawer = selectedDrawer, let quote = currentQuote, let context, let vault = chosenVault else { return }
        draft = VaultDraft(drawer: drawer, vault: vault, quote: quote, network: context.network)
        preparationIssue = nil
        isReviewPresented = true
    }

    // MARK: Vérification → PIN / tap (`SigningFlowModel`)

    /// Ce qui a été signé, pour les écrans d'après, y compris une opération en attente sur laquelle le parcours s'est rouvert.
    var summary: VaultSummary? {
        signed.map { VaultSummary($0.prepared.draft) } ?? resumed.flatMap { VaultSummary($0, network: service.network) }
    }

    /// Un envoi ou un swap qui attend son issue bloque le vault au lieu d'être repris (F3c).
    override func resumes(_ pending: PendingSend) -> Bool { VaultSummary(pending, network: service.network) != nil }

    /// Pas pendant qu'un nouveau devis remplace le brouillon.
    override func confirmReview() {
        guard stage == .idle, draft != nil, !blockedByPendingPayment, !isRefreshingQuote else { return }
        preparationIssue = nil
        super.confirmReview()
    }

    static func preparationIssue(for error: Error) -> PreparationIssue {
        if let wording = FeeAccountError.wording(error) { return .passkey(wording) }
        return switch error {
        case VaultServiceError.priceMoved, YieldError.belowMinimum, YieldError.fewerShares: .priceMoved
        case PaymentClient.PaymentError.insufficientBalance, YieldError.insufficientBalance: .insufficientBalance
        case let error as PasskeyError: .passkey(error.approvalMessage)
        case YieldError.notEnoughShares: .notEnoughShares
        case YieldError.notEnoughLiquidity: .notEnoughLiquidity
        case VaultServiceError.vaultUnavailable, YieldError.vaultUnavailable: .vaultUnavailable
        case YieldError.capReached: .capReached
        case YieldError.implausibleValue: .implausible
        default: .other
        }
    }

    /// Le vault a bougé : rien n'a été signé ; l'écran le dit (comme E4p) et un nouveau devis est demandé tout de suite.
    private func amountDidMove() async {
        guard let draft else { return }
        amountMoved = AmountMoved(old: Self.movedAmount(of: draft))
        await fetchNewAmount()
    }

    /// Retrait : le minimum reçu ; dépôt : les parts attendues.
    static func movedAmount(of draft: VaultDraft) -> Decimal {
        draft.action == .withdraw ? (draft.quote.minimum ?? draft.amount) : draft.quote.sharesAmount
    }

    /// Nouveau devis pour le même tiroir et le même montant.
    func fetchNewAmount() async {
        guard let draft, var moved = amountMoved else { return }
        moved.failed = false
        moved.newDraft = nil
        amountMoved = moved
        isRefreshingQuote = true
        defer { isRefreshingQuote = false }
        do {
            let quote = draft.action == .deposit
                ? try await service.depositQuote(drawer: draft.drawer, amount: draft.amount, paying: draft.vault.asset)
                : try await service.withdrawQuote(drawer: draft.drawer, amount: draft.quote.all ? 0 : draft.amount, all: draft.quote.all)
            moved.newDraft = VaultDraft(drawer: draft.drawer, vault: draft.vault, quote: quote, network: draft.network)
        } catch {
            technicalDetails = error.technicalDetails
            moved.failed = true
        }
        if amountMoved != nil { amountMoved = moved }
    }

    /// « See new amount » : retour à une vérification **complète** avec les nouvelles bornes, jamais une signature directe.
    func acceptNewAmount() {
        guard stage == .idle, let newDraft = amountMoved?.newDraft else { return }
        draft = newDraft
        quoteState = .quoted(newDraft.quote)
        amountMoved = nil
        preparationIssue = nil
    }

    /// « Change the amount » : retour à la saisie.
    func changeAmount() {
        guard stage == .idle else { return }
        isReviewPresented = false
    }

    override func record(_ signed: SignedVault, trace: PaymentTrace) -> PendingSend {
        let draft = signed.prepared.draft
        let summary = VaultSummary(draft)
        return PendingSend(
            trace: trace, recipient: draft.vault.id, recipientName: draft.vault.name,
            drawerTitle: draft.drawer.title, asset: draft.vault.asset.rawValue, amount: summary.amount, signedAt: .now,
            vault: PendingVault(action: draft.action.rawValue, vaultName: draft.vault.name, shares: summary.shares, minimumReceived: summary.minimumOut)
        )
    }

    override func receipt(for pending: PendingSend, transactionHash: String) -> VaultReceipt? {
        summary.map {
            VaultReceipt(
                summary: $0, transactionHash: transactionHash, sentAt: pending.signedAt,
                explorerURL: service.explorerURL(transactionHash: transactionHash), shares: $0.shares, received: nil
            )
        }
    }

    /// Le vault a bougé pendant la préparation refaite juste avant le tap, ou plus assez de parts, de liquidité ou de solde :
    /// retour à la vérification, rien n'a été signé.
    override func returnsToReview(_ error: Error) -> Bool {
        switch error {
        case VaultServiceError.priceMoved, YieldError.belowMinimum, YieldError.fewerShares, YieldError.notEnoughShares,
             YieldError.notEnoughLiquidity, YieldError.insufficientBalance, PaymentClient.PaymentError.insufficientBalance,
             YieldError.implausibleValue: true
        default: false
        }
    }

    override func preparationFailed(_ error: Error) async {
        let issue = Self.preparationIssue(for: error)
        if issue == .priceMoved {
            await amountDidMove()
        } else {
            preparationIssue = issue
        }
    }

    override func finish() {
        quoteTask?.cancel()
        super.finish()
    }

    /// F5, et le reçu : « See my position » ouvre F6 pour le tiroir de l'opération (adresse du tiroir).
    var onSeePosition: ((String) -> Void)?

    func seePosition() {
        guard let address = summary?.drawerAddress ?? draft?.drawer.address else { return finish() }
        waitTask?.cancel()
        quoteTask?.cancel()
        onSeePosition?(address)
    }

    /// Les protocoles traversés, pour l'avertissement (« DeFindex », « Blend »).
    var protocols: [String] { draft?.vault.protocols ?? context?.vault.protocols ?? ["DeFindex", "Blend"] }
}
