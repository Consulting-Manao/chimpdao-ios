import Foundation
import stellarsdk

/// Le vrai service du prêt XOXNO pour un marché (phase 7, décisions de Barth du 2026-10-16 : dépôt et retrait ; l'XLM à côté
/// de l'USDC depuis le 2026-12-14), sur le modèle de `ChainVaultService` pour réutiliser les écrans du vault : tiroirs et cartes lus comme Envoyer, marché et
/// positions lus par `XoxnoAdapter`, signature par la carte, frais par le compte de frais. Ne fait aucune crypto lui-même.
///
/// Différences avec le vault : pas de parts (un dépôt garde le montant exact), un retrait est un montant exact (ou « tout »),
/// et ce qu'on peut retirer est calculé **avant** de proposer un retrait (limite d'utilisation comprise), puis relu juste
/// avant de signer. Gel, pause et plafond sont relus avant de signer.
///
/// L'arbre déclaré est signé avant toute simulation, par le Main account (ses cartes et passkeys) ou par la seule carte
/// d'un wallet.
final class ChainLendingService: VaultService {
    let session: AppSession
    let config: ChimpNetworkConfig
    var network: StellarNetwork { config.network }
    private let drawers: ChainSendService
    private let client: SorobanClient
    private let integrations: IntegrationCallClient
    private let adapter: XoxnoAdapter?
    private let sendAsset: SendAsset?
    /// Le pot de ce marché (`.xoxno` pour l'USDC, `.xoxnoXLM`).
    let mark: ChimpPotProtocol
    private let signer: ChipSigner
    private let payer: FeePayer

    init(
        session: AppSession,
        mark: ChimpPotProtocol = .xoxno,
        drawers: ChainSendService? = nil,
        signer: ChipSigner = NFCChipSigner(),
        payer: FeePayer? = nil
    ) {
        self.session = session
        config = session.config
        self.drawers = drawers ?? ChainSendService(session: session, signer: signer)
        client = SorobanClient(config: config)
        integrations = IntegrationCallClient(client: client, config: config)
        let reader = SimulationReader(client: client, cache: .shared)
        let assets = (try? SACClient.stellarAssets(config: config)) ?? []
        self.mark = mark
        // Le marché de ce pot ; aucun (pot d'un autre protocole, ou marché absent de ce réseau) : `noVault`.
        if let market = config.integrations?.xoxno, let code = market.assetCodes.first(where: { ChimpPotProtocol.xoxno($0) == mark }),
           let asset = assets.first(where: { $0.code == code }) {
            adapter = XoxnoAdapter(
                market: market, asset: IntegrationAsset(code: asset.code, contract: asset.contract), reader: reader,
                ledger: SorobanXoxnoLedger(client: client)
            )
            sendAsset = SendAsset(code: asset.code)
        } else {
            adapter = nil
            sendAsset = nil
        }
        self.signer = signer
        self.payer = payer ?? FeeAccounts.live(config).payer
    }

    /// Un service par marché XOXNO du réseau que Grow sait montrer, par pot.
    static func markets(session: AppSession) -> [ChimpPotProtocol: any VaultService] {
        let marks = (session.config.integrations?.xoxno?.assetCodes ?? []).compactMap(ChimpPotProtocol.xoxno)
        return Dictionary(uniqueKeysWithValues: marks.map { ($0, ChainLendingService(session: session, mark: $0)) })
    }

    private func lending() throws -> (XoxnoAdapter, SendAsset) {
        guard let adapter, let sendAsset else { throw VaultServiceError.noVault }
        return (adapter, sendAsset)
    }

    // MARK: Contexte

    func fetchContext() async throws -> VaultContext {
        let (adapter, asset) = try lending()
        // Les tiroirs et l'état du marché sont indépendants : lus ensemble.
        async let contextRead = drawers.fetchContext()
        async let stateRead = adapter.state()
        let context = try await contextRead
        let state: XoxnoMarketState
        do {
            state = try await stateRead
        } catch {
            throw Self.unavailable(error)
        }
        // Tous les marchés XOXNO paient depuis la même réserve : la base de ce pot ne compte que son actif.
        let records = (session.wallet.account.map { session.activity.activity(of: $0.address).records } ?? []).filter { $0.assetCode == asset.code }
        // Les positions de tous les tiroirs, lues ensemble ; l'ordre des tiroirs est gardé.
        let found: [XoxnoPositions]
        do {
            found = try await withThrowingTaskGroup(of: (Int, XoxnoPositions).self) { group in
                for (index, drawer) in context.drawers.enumerated() {
                    // Comme les positions du vault (`ReadCache`, vidée après chaque envoi).
                    group.addTask { [config] in
                        (index, try await ReadCache.shared.read("defi:xoxno:\(config.passphrase):\(asset.code):\(drawer.address)") {
                            try await adapter.positions(holder: drawer.address)
                        })
                    }
                }
                var result: [(Int, XoxnoPositions)] = []
                for try await entry in group { result.append(entry) }
                return result.sorted { $0.0 < $1.0 }.map(\.1)
            }
        } catch {
            throw Self.unavailable(error)
        }
        var holdings: [VaultHolding] = []
        for (drawer, positions) in zip(context.drawers, found) {
            holdings += Self.holdings(positions.listed, drawer: drawer, records: records, pool: adapter.market.pool)
        }
        return VaultContext(
            network: context.network, drawers: context.drawers, vault: Self.info(adapter: adapter, asset: asset, mark: mark, state: state),
            holdings: holdings, isComplete: found.allSatisfy(\.isComplete)
        )
    }

    static func info(adapter: XoxnoAdapter, asset: SendAsset, mark: ChimpPotProtocol, state: XoxnoMarketState) -> VaultInfo {
        VaultInfo(
            id: adapter.market.pool, name: adapter.label.name, protocols: ["XOXNO"], asset: asset,
            invested: SwapUnits.amount(fromUnits: state.borrowed), totalManaged: SwapUnits.amount(fromUnits: state.supplied),
            kind: .lending, mark: mark, withdrawableNow: SwapUnits.amount(fromUnits: state.marketWithdrawable),
            depositsBlocked: state.paused || state.frozen || state.remainingCap <= 0, withdrawalsBlocked: state.paused
        )
    }

    /// Une ligne par position du tiroir ; celle qu'on peut déplacer d'abord. Une position à renouveler n'a pas de valeur
    /// connue : `value` vaut 0 mais `condition` le dit, et rien ne l'affiche comme zéro.
    static func holdings(_ positions: [XoxnoPosition], drawer: SendDrawer, records: [ActivityRecord], pool: String) -> [VaultHolding] {
        positions.map { position in
            let condition: HoldingCondition = switch position.status {
            case .needsRenewal: .needsRenewal
            case .live(_, _, let hasDebt): hasDebt ? .hasDebt : .movable
            }
            let value = position.value.map { SwapUnits.amount(fromUnits: $0) } ?? 0
            return VaultHolding(
                drawerID: drawer.id, drawerAddress: drawer.address, shares: value, value: value,
                basis: VaultBasis.from(records: records, drawer: drawer.address, vault: pool), readAt: .now, condition: condition
            )
        }
        // La plus grosse position déplaçable d'abord : c'est celle qu'un retrait vise.
        .sorted { lhs, rhs in
            let (left, right) = (lhs.condition == .movable ? 0 : 1, rhs.condition == .movable ? 0 : 1)
            return left != right ? left < right : lhs.value > rhs.value
        }
    }

    private static func unavailable(_ error: Error) -> Error {
        if let yield = error as? YieldError, yield != .vaultUnavailable { return yield }
        return VaultServiceError.vaultUnavailable
    }

    // MARK: Devis

    func depositQuote(drawer: SendDrawer, amount: Decimal) async throws -> VaultQuote {
        let (_, asset) = try lending()
        let units = try SwapUnits.units(of: amount, asset: asset)
        guard units > 0 else { throw YieldError.amountTooSmall }
        return VaultQuote(action: .deposit, amount: amount, shares: TokenAmount(units), expectedOut: nil, minimumOut: nil, all: false)
    }

    /// Le montant exact qui reviendra, après avoir vérifié qu'il peut sortir **maintenant** : position relue, retirable
    /// du marché relu. « Tout » : la valeur de la position, si le marché la laisse sortir en entier.
    func withdrawQuote(drawer: SendDrawer, amount: Decimal, all: Bool) async throws -> VaultQuote {
        let (adapter, asset) = try lending()
        let (_, value, state) = try await freshPosition(of: drawer, adapter: adapter)
        guard !state.paused else { throw YieldError.vaultUnavailable }
        let units = all ? value : try SwapUnits.units(of: amount, asset: asset)
        guard units > 0 else { throw YieldError.amountTooSmall }
        guard units <= value else { throw YieldError.notEnoughShares }
        guard units <= state.withdrawable(position: value) else { throw YieldError.notEnoughLiquidity }
        return VaultQuote(
            action: .withdraw, amount: SwapUnits.amount(fromUnits: units), shares: TokenAmount(units),
            expectedOut: TokenAmount(units), minimumOut: TokenAmount(units), all: all
        )
    }

    /// La plus grosse position déplaçable du tiroir (un tiroir peut en avoir plusieurs : chaque dépôt en ouvre une), sa
    /// valeur et le marché, relus. Un retrait vise une position à la fois, la plus grosse d'abord.
    private func freshPosition(of drawer: SendDrawer, adapter: XoxnoAdapter) async throws -> (XoxnoPosition, Int128, XoxnoMarketState) {
        async let stateRead = adapter.state()
        let positions = try await adapter.positions(holder: drawer.address).listed
        guard let position = positions.filter(\.canMove).max(by: { ($0.value ?? 0) < ($1.value ?? 0) }), let value = position.value, value > 0 else {
            throw positions.contains { $0.status == .needsRenewal } ? YieldError.vaultUnavailable : YieldError.notEnoughShares
        }
        return (position, value, try await stateRead)
    }

    // MARK: Avant le tap

    func prepare(_ draft: VaultDraft) async throws -> PreparedVault {
        try await SorobanClient(config: session.config).checkCanPay(try await session.feeAccount(payer))
        let (adapter, asset) = try lending()
        // Juste avant une signature, l'état du vault et la position sont relus sur la chaîne, rien de `ReadCache`.
        ReadCache.shared.clear()
        let source = try config.readAccount()
        let call: ContractCall
        let shown: SignedTerms
        var allValue: TokenAmount?
        switch draft.action {
        case .deposit:
            let units = try SwapUnits.units(of: draft.amount, asset: asset)
            // Solde relu : on ne signe jamais sur un solde inconnu ou insuffisant.
            async let heldRead = SACClient(client: client).balance(token: adapter.asset.contract, holder: draft.drawer.address, source: source)
            async let stateRead = adapter.state()
            try PaymentClient.checkBalance(try await heldRead, units: UInt64(units))
            let state = try await stateRead
            guard !state.paused, !state.frozen else { throw YieldError.vaultUnavailable }
            guard Int128(units) <= state.remainingCap else { throw YieldError.capReached }
            // Revue de sécurité F4 : chaque dépôt ouvre une nouvelle position, jamais un numéro lu sur le réseau.
            call = try adapter.supplyCall(from: draft.drawer.address, units: TokenAmount(Int128(units)))
            shown = SignedTerms(
                action: .deposit, contract: adapter.market.controller, authorizer: draft.drawer.address, assetIn: adapter.asset.contract,
                amountIn: Int128(units), assetOut: adapter.market.controller, minimumOut: nil, route: [], deadline: nil
            )
        case .withdraw:
            guard let minimum = draft.quote.minimumOut else { throw VaultServiceError.priceMoved }
            // Le montant **du brouillon** (celui de l'écran) ; position et marché relus : il doit encore pouvoir sortir.
            let (position, value, state) = try await freshPosition(of: draft.drawer, adapter: adapter)
            guard !state.paused else { throw YieldError.vaultUnavailable }
            let wanted = draft.quote.all ? value : draft.quote.shares.units
            guard draft.quote.all ? value >= minimum.units : wanted <= value else { throw YieldError.notEnoughShares }
            guard wanted <= state.withdrawable(position: value) else { throw YieldError.notEnoughLiquidity }
            call = try adapter.withdrawCall(position: position, units: TokenAmount(wanted), all: draft.quote.all)
            allValue = draft.quote.all ? minimum : nil
            shown = SignedTerms(
                action: .withdraw, contract: adapter.market.controller, authorizer: draft.drawer.address, assetIn: adapter.market.controller,
                amountIn: draft.quote.all ? 0 : wanted, assetOut: adapter.asset.contract, minimumOut: minimum.units, route: [], deadline: nil
            )
        }
        let now = UInt64(Date().timeIntervalSince1970)
        try BoundsCheck.verify(shown: shown, signed: try adapter.terms(of: call, allValue: allValue), quotedOut: draft.quote.expectedOut?.units, now: now)

        let authorizer: CallAuthorizer
        var pocketCard: ChipPublicKey?
        switch draft.drawer.kind {
        case .main:
            authorizer = .account(draft.drawer.address)
        case .card:
            guard let key = drawers.cardKey(drawerID: draft.drawer.id) else { throw VaultServiceError.unknownDrawer(draft.drawer.id) }
            authorizer = .pocket(draft.drawer.address)
            pocketCard = key
        }
        do {
            let integration = try await integrations.prepare(call: call, authorizer: authorizer, shape: adapter.authShape(), pocketCard: pocketCard)
            return PreparedVault(draft: draft, integration: integration)
        } catch {
            // La simulation du Main account exécute l'appel : un refus de XOXNO a un nom (liquidité, pause, plafond).
            throw XoxnoAdapter.yieldError(for: error) ?? error
        }
    }


    func refreshedIfNeeded(_ prepared: PreparedVault) async throws -> PreparedVault {
        guard let integration = prepared.integration else { return try await self.prepare(prepared.draft) }
        do {
            try await integrations.checkFresh(integration)
            return prepared
        } catch IntegrationCallClient.SigningError.authorizationExpiring {
            return try await self.prepare(prepared.draft)
        }
    }

    // MARK: Le tap

    func readCard(for prepared: PreparedVault) async throws -> CardRead<SignedVault> {
        guard let integration = prepared.integration else { throw VaultServiceError.unknownDrawer(prepared.draft.drawer.id) }
        switch try await signer.readOrSign(digests: [integration.digest], acceptedKeys: integration.approvers.cards) {
        case .needsPIN(let card):
            let local = drawers.localCard(card.publicKey)
            return CardRead(check: CardCheck(cardName: local.name, cardColor: local.color, usesPin: true, publicKey: card.publicKey), signed: nil)
        case .signed(let signed):
            let local = drawers.localCard(signed.card.publicKey)
            return CardRead(
                check: CardCheck(cardName: local.name, cardColor: local.color, usesPin: false, publicKey: signed.card.publicKey),
                signed: SignedVault(prepared: prepared, cardName: local.name, approval: .card(signed))
            )
        }
    }

    func sign(_ prepared: PreparedVault, pin: String?, onlyCard: ChipPublicKey?) async throws -> SignedVault {
        guard let integration = prepared.integration else { throw VaultServiceError.unknownDrawer(prepared.draft.drawer.id) }
        let keys = onlyCard.map { only in integration.approvers.cards.filter { $0 == only } } ?? integration.approvers.cards
        let signed = try await signer.sign(digests: [integration.digest], acceptedKeys: keys, pin: pin)
        return SignedVault(prepared: prepared, cardName: drawers.localCard(signed.card.publicKey).name, approval: .card(signed))
    }

    func signWithPasskey(_ prepared: PreparedVault) async throws -> SignedVault {
        guard let integration = prepared.integration else { throw VaultServiceError.unknownDrawer(prepared.draft.drawer.id) }
        let approval = try await drawers.approveWithPasskey(digest: integration.digest, approvers: integration.approvers)
        return SignedVault(prepared: prepared, cardName: drawers.approverName(approval), approval: approval)
    }

    func knownCard(_ key: ChipPublicKey) -> KnownCard? {
        drawers.knownCard(key)
    }

    // MARK: Après le tap

    func trace(for signed: SignedVault) throws -> PaymentTrace {
        guard let integration = signed.prepared.integration else { throw VaultServiceError.unknownDrawer(signed.prepared.draft.drawer.id) }
        return try Self.trace(of: signed.prepared, integration: integration, asset: try lending().0.asset.contract)
    }

    func submit(_ signed: SignedVault, onProgress: @escaping (PaymentProgress) -> Void) async throws -> VaultReceipt {
        let prepared = signed.prepared
        guard let integration = prepared.integration, let approval = signed.approval else {
            throw VaultServiceError.unknownDrawer(prepared.draft.drawer.id)
        }
        let (adapter, _) = try lending()
        let trace = try Self.trace(of: prepared, integration: integration, asset: adapter.asset.contract)
        let hash = try await integrations.submit(integration, signed: approval, trace: trace, fee: try await session.feeAccount(payer), onProgress: onProgress)
        let value = try? await client.transactionReturnValue(hash)
        let receipt = VaultReceipt(
            summary: VaultSummary(prepared.draft), transactionHash: hash, sentAt: .now, explorerURL: explorerURL(transactionHash: hash),
            shares: nil, received: prepared.draft.action == .withdraw ? value.flatMap(Self.withdrawn).map(SwapUnits.amount(fromUnits:)) : nil
        )
        if let account = session.wallet.account?.address {
            session.recordActivity(receipt.activityRecord(vault: adapter.market.pool, label: adapter.label), account: account)
        }
        return receipt
    }

    /// La trace de « Check again » : l'actif va du tiroir à la réserve (dépôt) ou en revient (retrait). Unités prises dans
    /// le devis (une position a 7 décimales, intérêts compris, quand le pavé de l'USDC n'en a que 2).
    static func trace(of prepared: PreparedVault, integration: PreparedIntegrationCall, asset: String) throws -> PaymentTrace {
        let draft = prepared.draft
        let units = draft.action == .withdraw ? (draft.quote.expectedOut?.units ?? draft.quote.shares.units) : draft.quote.shares.units
        guard units > 0, let whole = UInt64(exactly: units) else { throw YieldError.amountTooSmall }
        var trace = integration.trace(token: asset, destination: draft.vault.id, units: whole)
        if draft.action == .withdraw {
            trace.eventSender = draft.vault.id
            trace.eventRecipient = draft.drawer.address
        }
        return trace
    }

    /// Montant revenu, dans la valeur rendue par `withdraw` : `Vec<(HubAssetKey, i128)>`.
    static func withdrawn(_ returnValue: SCValXDR) -> Int128? {
        guard let rows = returnValue.vec, rows.count == 1, let pair = rows[0].vec, pair.count == 2 else { return nil }
        return ContractArgument.int128(pair[1])
    }

    func check(_ trace: PaymentTrace) async throws -> PaymentCheck {
        let pending = session.wallet.pendingSend
        let result = try await drawers.check(trace)
        if case .sent(let hash) = result, let pending, let summary = VaultSummary(pending, network: config.network),
           let account = session.wallet.account?.address, let adapter {
            let value = try? await client.transactionReturnValue(hash)
            let receipt = VaultReceipt(
                summary: summary, transactionHash: hash, sentAt: pending.signedAt, explorerURL: explorerURL(transactionHash: hash),
                shares: nil, received: summary.action == .withdraw ? value.flatMap(Self.withdrawn).map(SwapUnits.amount(fromUnits:)) : nil
            )
            session.recordActivity(receipt.activityRecord(vault: adapter.market.pool, label: adapter.label), account: account)
        }
        return result
    }

    var pendingSend: PendingSend? { session.wallet.pendingSend }

    func setPendingSend(_ pending: PendingSend?) throws {
        try session.setPendingSend(pending)
    }

    func explorerURL(transactionHash: String) -> URL? {
        config.explorerURL(transactionHash: transactionHash)
    }
}
