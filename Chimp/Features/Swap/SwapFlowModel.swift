import Foundation
import Observation

/// ViewModel du parcours Swap (E3, D2 de la tranche 2) : tiroir, actifs donné et reçu, montant, devis en direct, puis
/// vérification, PIN et tap, et les mêmes états d'envoi qu'Envoyer (série C).
///
/// La signature et l'issue sont celles d'Envoyer et de Vault (`SigningFlowModel`).
///
/// Affichage : des quantités d'actifs seulement, jamais de dollars tirés d'un pool (décision du 2026-10-14).
/// Ne fait aucun calcul crypto et ne connaît que le protocole `SwapService`.
@Observable
final class SwapFlowModel: SigningFlowModel<SwapDraft, PreparedSwap, SignedSwap, SwapReceipt> {
    enum LoadPhase: Equatable {
        case loading
        case loaded
        case failed
    }

    /// Le devis en direct de l'écran Swap.
    enum QuoteState: Equatable {
        /// Pas de montant : rien à demander.
        case idle
        case loading
        case quoted(SwapQuoteSummary)
        case failed(QuoteIssue)
    }

    enum QuoteIssue: Equatable {
        /// Aucune route entre ces actifs.
        case noRoute
        /// Aucun protocole n'a répondu (leurs noms).
        case protocolUnavailable([String])
        /// Le devis est invraisemblable (`Slippage.isPlausible`) : rien n'est affiché comme un prix.
        case implausibleQuote
        /// Réseau.
        case network
    }

    /// Problème de montant. Montant nul : pas de message, bouton désactivé.
    enum AmountIssue: Equatable {
        case insufficient(drawer: String, available: Decimal, asset: SendAsset)
    }

    /// E4p · Le prix a bougé : rien n'a été signé. L'ancien minimum, et le nouveau devis dès qu'il est arrivé.
    struct PriceMoved: Equatable {
        let oldMinimum: Decimal
        let received: SendAsset
        /// Le nouveau brouillon (nouveau devis, même tolérance) ; `nil` tant qu'il n'est pas arrivé, ou s'il n'a pas pu l'être.
        var newDraft: SwapDraft?
        /// Le nouveau devis n'a pas pu être lu : « Try again ».
        var failed = false
    }

    /// Préparation ratée (avant la carte) : rien n'a été signé.
    enum PreparationIssue: Equatable {
        /// Le prix a bougé sous le minimum affiché : nouveau devis à revoir.
        case priceMoved
        case insufficientBalance
        case noRoute
        /// Le nouveau devis est invraisemblable : rien n'est signé.
        case implausibleQuote
        case protocolUnavailable
        /// L'émetteur a gelé cet actif dans ce tiroir (relu juste avant de signer).
        case frozen(SendAsset)
        /// La passkey n'a pas approuvé, ou le compte de frais n'est pas prêt : la phrase à montrer.
        case passkey(String)
        /// Réseau, serveur, refus inattendu.
        case other
    }

    // MARK: État

    private(set) var loadPhase: LoadPhase = .loading
    private(set) var context: SwapContext?
    /// L'actif que son émetteur a gelé entre la signature et l'envoi (relu après l'échec) : « Etherfuse froze your CETES ».
    private(set) var frozenAtSend: SendAsset?
    private(set) var selectedDrawerID = "main"
    private(set) var given: SendAsset = .xlm
    private(set) var received: SendAsset = .usdc
    private(set) var amount = AmountEntry()
    private(set) var rejectedKeyCount = 0
    /// Tolérance de slippage, 0,5 % par défaut, 3 % au plus.
    private(set) var slippageBasisPoints = Slippage.defaultBasisPoints
    private(set) var quoteState: QuoteState = .idle

    /// Ce que propose la feuille des actifs (E3p) sur ce réseau.
    var assets: [SendAsset] { service.assets }
    /// Les protocoles interrogés pour un devis sur ce réseau.
    var protocolNames: [String] { service.protocolNames }

    var isReviewPresented = false
    var isDrawerSheetPresented = false

    private(set) var preparationIssue: PreparationIssue?
    /// E4p, affiché par-dessus la vérification.
    private(set) var priceMoved: PriceMoved?
    private var quoteTask: Task<Void, Never>?

    private let service: any SwapService

    init(
        service: some SwapService,
        signingOrder: SigningOrder = .pinThenTap,
        initialDrawerID: String? = nil,
        prefill: SwapPrefill? = nil,
        timing: FlowTiming = FlowTiming()
    ) {
        self.service = service
        super.init(service: service, signingOrder: signingOrder, timing: timing)
        if let initialDrawerID { selectedDrawerID = initialDrawerID }
        if let prefill {
            prefillDrawerAddress = prefill.drawerAddress
            given = prefill.given
            received = prefill.received
            if let value = prefill.amount, value > 0, value == value.truncated(to: prefill.given.maxFractionDigits) {
                amount = AmountEntry(value, maxFractionDigits: prefill.given.maxFractionDigits, minFractionDigits: prefill.given == .usdc ? 2 : 0)
            }
        }
    }

    /// Tiroir du préremplissage, retrouvé par son adresse une fois les tiroirs lus.
    private var prefillDrawerAddress: String?

    /// Préremplissage demandé (« Swap again ») : le devis est demandé dès que les tiroirs sont lus.
    private var needsInitialQuote: Bool { amount.value > 0 && quoteState == .idle }

    // MARK: Chargement

    override func load() async {
        loadPhase = .loading
        do {
            let context = try await service.fetchContext()
            self.context = context
            if let address = prefillDrawerAddress, let drawer = context.drawers.first(where: { $0.address == address }) {
                selectedDrawerID = drawer.id
                prefillDrawerAddress = nil
            }
            if !context.drawers.contains(where: { $0.id == selectedDrawerID }) {
                selectedDrawerID = context.drawers.first?.id ?? "main"
            }
            loadPhase = context.drawers.isEmpty ? .failed : .loaded
            if loadPhase == .loaded, needsInitialQuote { await refreshQuote() }
        } catch is CancellationError {
        } catch {
            loadPhase = .failed
        }
    }

    // MARK: E3f · Un envoi attend son issue

    /// E3f « Check again » : vérifie l'envoi en attente. Issue certaine : le swap redevient possible. Sinon le bandeau
    /// reste (Envoyer montre le détail).
    func checkPendingPayment() async {
        if await clearBlockingPayment(), context == nil { await load() }
    }

    // MARK: E3 · Tiroir, actifs, montant

    var drawers: [SendDrawer] { context?.drawers ?? [] }
    var selectedDrawer: SendDrawer? { drawers.first { $0.id == selectedDrawerID } ?? drawers.first }
    var canChooseDrawer: Bool { drawers.count > 1 }
    var available: Decimal { selectedDrawer?.balance(of: given) ?? 0 }

    var amountIssue: AmountIssue? {
        guard let drawer = selectedDrawer, amount.value > available else { return nil }
        return .insufficient(drawer: drawer.title, available: available, asset: given)
    }

    /// L'actif (donné ou reçu) que son émetteur a gelé dans ce tiroir, lu sur la chaîne : aucun devis, aucun swap.
    var frozenAsset: SendAsset? {
        guard let drawer = selectedDrawer, let frozen = context?.frozen[drawer.id] else { return nil }
        return [given, received].first { frozen.contains($0) }
    }

    /// Le devis affiché, s'il correspond exactement à ce qui est à l'écran (tiroir, actifs, montant).
    var currentQuote: SwapQuoteSummary? {
        guard case .quoted(let quote) = quoteState, quote.given == given, quote.received == received,
              quote.amountIn == amount.value else { return nil }
        return quote
    }

    /// Minimum reçu au slippage choisi, pour le devis affiché.
    var currentMinimum: Decimal? {
        currentQuote.map { SwapUnits.amount(fromUnits: Slippage.minimum(of: $0.expectedOutUnits, basisPoints: slippageBasisPoints), asset: $0.received) }
    }

    var canReview: Bool {
        loadPhase == .loaded && selectedDrawer != nil && amount.value > 0 && amountIssue == nil && currentQuote != nil
            && !blockedByPendingPayment && frozenAsset == nil
    }

    func press(_ key: ChimpKeypadKey) {
        if amount.apply(key, maxFractionDigits: given.maxFractionDigits) {
            amountChanged()
        } else {
            rejectedKeyCount += 1
        }
    }

    func setAmount(_ value: Decimal) {
        amount = AmountEntry(value, maxFractionDigits: given.maxFractionDigits, minFractionDigits: given == .usdc ? 2 : 0)
        amountChanged()
    }

    /// Tout le solde de l'actif donné dans ce tiroir (les frais sont payés par ChimpDAO).
    func setMax() {
        setAmount(available)
    }

    func showDrawerSheet() {
        guard canChooseDrawer else { return }
        isDrawerSheetPresented = true
    }

    func select(drawerID: String) {
        selectedDrawerID = drawerID
        isDrawerSheetPresented = false
        // Un tiroir gelé n'avait pas de devis : en quittant le gel, le devis est demandé.
        if quoteState == .idle, amount.value > 0 { amountChanged() }
    }

    /// ⇅ : l'actif donné et l'actif reçu s'échangent ; le montant garde au plus les décimales du nouvel actif.
    func flipAssets() {
        swap(&given, &received)
        amount = amount.clamped(toFractionDigits: given.maxFractionDigits)
        amountChanged()
    }

    /// Un côté du swap.
    enum Side: Identifiable {
        case given, received
        var id: Self { self }
    }

    /// Choix d'un actif pour un côté (feuille E3p) : l'actif de l'autre côté échange les deux (jamais le même des deux
    /// côtés) ; un troisième actif (CETES) remplace seulement ce côté.
    func choose(_ asset: SendAsset, for side: Side) {
        let (current, other) = side == .given ? (given, received) : (received, given)
        guard asset != current else { return }
        if asset == other { return flipAssets() }
        if side == .given { given = asset } else { received = asset }
        // Sans route entre les deux, l'autre côté passe sur un partenaire qui en a une : l'USDC, sinon le seul possible
        // (xSolvBTC ↔ SolvBTC). Retour de Barth, 2026-11-05.
        if let code = SwapPairs.partner(for: asset.code, replacing: other.code, on: service.network), let partner = SendAsset(code: code) {
            if side == .given { received = partner } else { given = partner }
        }
        amount = amount.clamped(toFractionDigits: given.maxFractionDigits)
        amountChanged()
    }

    /// E3s : les trois tolérances proposées (maquette), 0,5 % par défaut. Pas de saisie libre.
    static let slippageOptions = [50, 100, 300]
    var isSlippageSheetPresented = false

    /// Minimum reçu pour une tolérance donnée, au devis affiché (E3s : « You get at least 98.68 USDC »).
    func minimum(atSlippage basisPoints: Int) -> Decimal? {
        currentQuote.map { SwapUnits.amount(fromUnits: Slippage.minimum(of: $0.expectedOutUnits, basisPoints: basisPoints), asset: $0.received) }
    }

    /// Taux du devis affiché, en quantités : « 1 XLM ≈ 0.2492 USDC » (4 décimales, tronqué). Jamais de dollars.
    var rate: Decimal? {
        guard let quote = currentQuote, quote.amountIn > 0 else { return nil }
        return (quote.expectedOut / quote.amountIn).truncated(to: 4)
    }

    /// Solde de l'actif reçu, puis après le swap (au devis) : « 620 → 719.68 USDC in Main ».
    var receivedBalanceLine: (before: Decimal, after: Decimal?) {
        let held = selectedDrawer?.balance(of: received) ?? 0
        return (held, currentQuote.map { held + $0.expectedOut })
    }

    /// Solde de l'actif donné, puis après le swap : « 800 → 400 XLM in Main » (`nil` après si le montant dépasse).
    var givenBalanceLine: (before: Decimal, after: Decimal?) {
        let value = amount.value
        guard value > 0, value <= available else { return (available, nil) }
        return (available, available - value)
    }

    /// Choisit la tolérance de slippage (en points de base). Refusée au-delà de 3 % : la valeur précédente reste.
    @discardableResult
    func setSlippage(_ basisPoints: Int) -> Bool {
        guard let checked = try? Slippage.checked(basisPoints) else { return false }
        slippageBasisPoints = checked
        isSlippageSheetPresented = false
        return true
    }

    // MARK: Devis en direct

    /// Après chaque changement : l'ancien devis ne vaut plus, un nouveau est demandé après une courte attente.
    private func amountChanged() {
        quoteTask?.cancel()
        guard amount.value > 0, frozenAsset == nil else {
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

    /// Demande un devis pour ce qui est à l'écran. Un devis arrivé pour un montant déjà changé est ignoré.
    func refreshQuote() async {
        let (given, received, value) = (given, received, amount.value)
        guard value > 0, frozenAsset == nil else {
            quoteState = .idle
            return
        }
        quoteState = .loading
        do {
            let quote = try await service.quote(given: given, received: received, amount: value)
            guard given == self.given, received == self.received, value == amount.value else { return }
            quoteState = .quoted(quote)
        } catch is CancellationError {
        } catch {
            guard given == self.given, received == self.received, value == amount.value else { return }
            technicalDetails = error.technicalDetails
            quoteState = .failed(Self.quoteIssue(for: error))
        }
    }

    static func quoteIssue(for error: Error) -> QuoteIssue {
        switch error {
        case SwapError.noRoute, SwapError.insufficientLiquidity: .noRoute
        case SwapError.implausibleQuote: .implausibleQuote
        case SwapServiceError.protocolUnavailable(let names): .protocolUnavailable(names)
        default: .network
        }
    }

    /// Fige le brouillon et ouvre la vérification.
    func continueToReview() {
        guard canReview, let drawer = selectedDrawer, let quote = currentQuote, let network = context?.network else { return }
        draft = SwapDraft(drawer: drawer, quote: quote, slippageBasisPoints: slippageBasisPoints, network: network)
        preparationIssue = nil
        isReviewPresented = true
    }

    // MARK: Vérification → PIN / tap (`SigningFlowModel`)

    /// Ce qui a été signé, pour les écrans d'après, y compris un swap en attente sur lequel le parcours s'est rouvert.
    var summary: SwapSummary? {
        signed.map { SwapSummary($0.prepared.draft) } ?? resumed.flatMap { SwapSummary($0, network: service.network) }
    }

    /// Un envoi (pas un swap) qui attend son issue bloque le swap au lieu d'être repris (un seul emplacement).
    override func resumes(_ pending: PendingSend) -> Bool { SwapSummary(pending, network: service.network) != nil }

    override func confirmReview() {
        guard stage == .idle, draft != nil, !blockedByPendingPayment else { return }
        preparationIssue = nil
        super.confirmReview()
    }

    static func preparationIssue(for error: Error) -> PreparationIssue {
        if let wording = FeeAccountError.wording(error) { return .passkey(wording) }
        return switch error {
        case SwapError.slippageExceeded, SwapError.deadlineExpired: .priceMoved
        case SwapError.noRoute, SwapError.insufficientLiquidity: .noRoute
        case SwapError.implausibleQuote: .implausibleQuote
        case let error as PasskeyError: .passkey(error.approvalMessage)
        case PaymentClient.PaymentError.insufficientBalance: .insufficientBalance
        case SwapServiceError.protocolUnavailable: .protocolUnavailable
        case SwapServiceError.frozen(let code): SendAsset(code: code).map(PreparationIssue.frozen) ?? .other
        default: .other
        }
    }

    /// E4p : le prix a bougé sous le minimum signé. Rien n'a été signé ; un nouveau devis est demandé tout de suite pour
    /// montrer le nouveau minimum (décision de Barth du 2026-10-14).
    private func priceDidMove() async {
        guard let draft else { return }
        priceMoved = PriceMoved(oldMinimum: draft.minimumOut, received: draft.received)
        await fetchNewPrice()
    }

    /// Nouveau devis pour le même swap (même tiroir, mêmes actifs, même montant, même tolérance).
    func fetchNewPrice() async {
        guard let draft, var moved = priceMoved else { return }
        moved.failed = false
        moved.newDraft = nil
        priceMoved = moved
        do {
            let quote = try await service.quote(given: draft.given, received: draft.received, amount: draft.amount)
            moved.newDraft = SwapDraft(drawer: draft.drawer, quote: quote, slippageBasisPoints: draft.slippageBasisPoints, network: draft.network)
        } catch {
            technicalDetails = error.technicalDetails
            moved.failed = true
        }
        if priceMoved != nil { priceMoved = moved }
    }

    /// « See new price » : retour à une vérification **complète** (E4) avec les nouvelles bornes ; jamais une signature
    /// directe (décision de Barth du 2026-10-14). Il faudra appuyer de nouveau sur « Looks good ».
    func acceptNewPrice() {
        guard stage == .idle, let newDraft = priceMoved?.newDraft else { return }
        draft = newDraft
        quoteState = .quoted(newDraft.quote)
        priceMoved = nil
        preparationIssue = nil
    }

    /// E4i « Change the amount » : retour à la saisie (E3).
    func changeAmount() {
        guard stage == .idle else { return }
        isReviewPresented = false
    }

    override func record(_ signed: SignedSwap, trace: PaymentTrace) -> PendingSend {
        let draft = signed.prepared.draft
        return PendingSend(
            trace: trace, recipient: signed.prepared.contract, recipientName: draft.quote.protocolName,
            drawerTitle: draft.drawer.title, asset: draft.given.rawValue, amount: draft.amount, signedAt: .now,
            swap: PendingSwap(
                receivedAsset: draft.received.rawValue, expectedReceived: draft.quote.expectedOut,
                minimumReceived: draft.minimumOut, protocolName: draft.quote.protocolName
            )
        )
    }

    override func receipt(for pending: PendingSend, transactionHash: String) -> SwapReceipt? {
        summary.map {
            SwapReceipt(
                summary: $0, transactionHash: transactionHash, sentAt: pending.signedAt,
                explorerURL: service.explorerURL(transactionHash: transactionHash), receivedAmount: nil
            )
        }
    }

    /// Le prix a bougé pendant la préparation refaite juste avant le tap, ou plus de route, ou plus assez : retour à la
    /// vérification (E4p pour le prix), rien n'a été signé.
    override func returnsToReview(_ error: Error) -> Bool {
        switch error {
        case SwapError.slippageExceeded, SwapError.deadlineExpired, SwapError.noRoute, SwapError.insufficientLiquidity,
             PaymentClient.PaymentError.insufficientBalance: true
        default: false
        }
    }

    override func preparationFailed(_ error: Error) async {
        let issue = Self.preparationIssue(for: error)
        if issue == .priceMoved {
            await priceDidMove()
        } else {
            preparationIssue = issue
        }
    }

    /// Gel entre la signature et l'envoi (décision de Barth du 2026-10-15) : on ne bloque pas l'envoi, mais l'échec est
    /// traduit, relu sur la chaîne.
    override func sendFailed(_ signed: SignedSwap) async {
        let draft = signed.prepared.draft
        let bonds = [draft.given, draft.received].filter { !$0.isSendable }
        if !bonds.isEmpty { frozenAtSend = await service.frozenAsset(in: draft.drawer, among: bonds) }
    }

    override func resend() {
        if canResend { frozenAtSend = nil }
        super.resend()
    }

    override func finish() {
        quoteTask?.cancel()
        super.finish()
    }

    /// « Swap again » (reçu) : un parcours neuf, prérempli (même tiroir, mêmes actifs, même montant), devis neuf.
    var onSwapAgain: ((SwapPrefill) -> Void)?

    /// Le bouton du reçu de E5 : seul « Swap again » relance le swap ; toute autre action est ignorée ici.
    func receiptAgain(_ again: ReceiptAgain) {
        guard case .swapAgain(let prefill) = again else { return }
        onSwapAgain?(prefill)
    }
}

/// Ce que « Swap again » préremplit : un swap déjà fait, à refaire au prix du moment (tout est revérifié).
struct SwapPrefill: Equatable, Hashable {
    /// Adresse du tiroir (Main account ou Pocket).
    let drawerAddress: String
    let given: SendAsset
    let received: SendAsset
    let amount: Decimal?
}
