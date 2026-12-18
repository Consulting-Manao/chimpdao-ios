import Foundation
import stellarsdk

/// Le vrai service d'un vault DeFindex (un par pot, `mark`), sur le réseau de la session : tiroirs et cartes lus comme
/// Envoyer (`ChainSendService`), vault lu et appels construits par `DeFindexAdapter`, signature par la carte, frais par le
/// compte de frais (`IntegrationCallClient`). Ne fait aucune crypto lui-même.
///
/// L'arbre déclaré est signé avant toute simulation, par le Main account (ses cartes et passkeys) ou par la seule carte
/// d'un wallet.
final class ChainVaultService: VaultService {
    let session: AppSession
    let config: ChimpNetworkConfig
    var network: StellarNetwork { config.network }
    private let drawers: ChainSendService
    private let client: SorobanClient
    private let integrations: IntegrationCallClient
    /// L'adaptateur de ce seul vault : la forme qu'il déclare ne revendique que ce vault et son actif.
    let adapter: DeFindexAdapter?
    private let venue: YieldVenue?
    /// Le pot de ce vault (`.defindex` pour l'XLM, `.defindexUSDC`).
    let mark: ChimpPotProtocol
    private let vaultConfig: IntegrationConfig.DeFindexVault?
    private let signer: ChipSigner
    private let payer: FeePayer

    init(
        session: AppSession,
        mark: ChimpPotProtocol,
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
        self.mark = mark
        // Le vault de ce pot ; aucun (pot d'un autre protocole, ou vault absent de ce réseau) : `noVault`.
        vaultConfig = config.integrations?.defindexVaults.first { ChimpPotProtocol.defindex($0.assetCode) == mark }
        let assets = (try? SACClient.stellarAssets(config: config)) ?? []
        venue = vaultConfig.flatMap { vault in
            assets.first { $0.code == vault.assetCode }.map { asset in
                YieldVenue(
                    id: vault.vault, name: vault.label.name, asset: IntegrationAsset(code: asset.code, contract: asset.contract),
                    underlyingProtocols: vault.underlyingProtocols
                )
            }
        }
        adapter = venue.map { DeFindexAdapter(vaults: [$0], reader: reader) }
        self.signer = signer
        self.payer = payer ?? FeeAccounts.live(config).payer
    }

    /// Un service par vault DeFindex du réseau que Grow sait montrer, par pot.
    static func vaults(session: AppSession) -> [ChimpPotProtocol: any VaultService] {
        let marks = (session.config.integrations?.defindexVaults ?? []).compactMap { ChimpPotProtocol.defindex($0.assetCode) }
        return Dictionary(uniqueKeysWithValues: marks.map { ($0, ChainVaultService(session: session, mark: $0)) })
    }

    private func vault() throws -> (DeFindexAdapter, YieldVenue, SendAsset) {
        guard let adapter, let venue, let asset = SendAsset(code: venue.asset.code) else { throw VaultServiceError.noVault }
        return (adapter, venue, asset)
    }

    // MARK: Contexte

    func fetchContext() async throws -> VaultContext {
        let (adapter, venue, asset) = try vault()
        // Les tiroirs et l'état du vault sont indépendants : lus ensemble.
        async let contextRead = drawers.fetchContext()
        async let stateRead = adapter.state(of: venue)
        let context = try await contextRead
        let state: DeFindexAdapter.VaultState
        do {
            state = try await stateRead
        } catch {
            throw Self.unavailable(error)
        }
        let records = session.wallet.account.map { session.activity.activity(of: $0.address).records } ?? []
        // Les positions de tous les tiroirs, lues ensemble ; l'ordre des tiroirs est gardé.
        let found: [[YieldPosition]]
        do {
            found = try await withThrowingTaskGroup(of: (Int, [YieldPosition]).self) { group in
                for (index, drawer) in context.drawers.enumerated() {
                    // Clé du terminal : `defi:{réseau}:{adresse}` (`ReadCache`, vidée après chaque envoi), plus le vault :
                    // chaque pot lit le sien.
                    group.addTask { [config] in
                        (index, try await ReadCache.shared.read("defi:defindex:\(config.passphrase):\(venue.id):\(drawer.address)") {
                            try await adapter.discover(holder: drawer.address)
                        })
                    }
                }
                var result: [(Int, [YieldPosition])] = []
                for try await entry in group { result.append(entry) }
                return result.sorted { $0.0 < $1.0 }.map(\.1)
            }
        } catch {
            throw Self.unavailable(error)
        }
        var holdings: [VaultHolding] = []
        for (drawer, positions) in zip(context.drawers, found) {
            for position in positions where position.venueID == venue.id {
                holdings.append(VaultHolding(
                    drawerID: drawer.id, drawerAddress: drawer.address, shares: SwapUnits.amount(fromUnits: position.shares),
                    value: SwapUnits.amount(fromUnits: position.value),
                    basis: VaultBasis.from(records: records, drawer: drawer.address, vault: venue.id), readAt: .now
                ))
            }
        }
        return VaultContext(
            network: context.network, drawers: context.drawers,
            vault: VaultInfo(
                id: venue.id, name: venue.name, protocols: venue.underlyingProtocols, asset: asset,
                invested: SwapUnits.amount(fromUnits: state.invested), totalManaged: SwapUnits.amount(fromUnits: state.totalManaged),
                mark: mark
            ),
            holdings: holdings
        )
    }

    /// Une panne du vault (réseau, contrat) dite simplement (F3b), sauf ce que le vault a refusé avec un nom.
    private static func unavailable(_ error: Error) -> Error {
        if error is YieldError, (error as? YieldError) != .vaultUnavailable { return error }
        return VaultServiceError.vaultUnavailable
    }

    // MARK: Devis

    func depositQuote(drawer: SendDrawer, amount: Decimal) async throws -> VaultQuote {
        let (adapter, venue, asset) = try vault()
        let units = try SwapUnits.units(of: amount, asset: asset)
        let shares = try await adapter.depositQuote(venue: venue, amount: TokenAmount(units))
        return VaultQuote(action: .deposit, amount: amount, shares: shares, expectedOut: nil, minimumOut: nil, all: false)
    }

    func withdrawQuote(drawer: SendDrawer, amount: Decimal, all: Bool) async throws -> VaultQuote {
        let (adapter, venue, asset) = try vault()
        let units = all ? 0 : try SwapUnits.units(of: amount, asset: asset)
        let position = YieldPosition(protocolID: adapter.id, venueID: venue.id, holder: drawer.address, shares: 0, value: 0)
        let quote = try await adapter.withdrawQuote(position: position, amount: TokenAmount(units), all: all)
        return VaultQuote(
            action: .withdraw, amount: all ? SwapUnits.amount(fromUnits: quote.expected.units) : amount, shares: quote.shares,
            expectedOut: quote.expected, minimumOut: quote.minimum, all: all
        )
    }

    // MARK: Avant le tap

    func prepare(_ draft: VaultDraft) async throws -> PreparedVault {
        try await SorobanClient(config: session.config).checkCanPay(try await session.feeAccount(payer))
        let (adapter, venue, asset) = try vault()
        // Juste avant une signature, l'état du vault et la position sont relus sur la chaîne, rien de `ReadCache`.
        ReadCache.shared.clear()
        let source = try config.readAccount()
        let call: ContractCall
        let shown: SignedTerms
        switch draft.action {
        case .deposit:
            let units = try SwapUnits.units(of: draft.amount, asset: asset)
            // Solde relu : on ne signe jamais sur un solde inconnu ou insuffisant.
            async let heldRead = SACClient(client: client).balance(token: venue.asset.contract, holder: draft.drawer.address, source: source)
            async let depositCall = adapter.depositCall(
                venue: venue, amount: TokenAmount(units), authorizer: draft.drawer.address, quoted: draft.quote.shares
            )
            try PaymentClient.checkBalance(try await heldRead, units: UInt64(units))
            call = try await depositCall
            shown = SignedTerms(
                action: .deposit, contract: venue.id, authorizer: draft.drawer.address, assetIn: venue.asset.contract, amountIn: units,
                assetOut: venue.id, minimumOut: nil, route: [], deadline: nil
            )
        case .withdraw:
            guard let minimum = draft.quote.minimumOut else { throw VaultServiceError.priceMoved }
            // Les parts et le minimum **du brouillon** (ceux de l'écran) ; le vault est relu pour vérifier qu'il rend au
            // moins ce minimum maintenant, sinon rien n'est signé.
            let position = YieldPosition(protocolID: adapter.id, venueID: venue.id, holder: draft.drawer.address, shares: 0, value: 0)
            async let freshQuote = adapter.withdrawQuote(position: position, amount: TokenAmount(draft.quote.shares.units), all: true)
            async let valueRead = adapter.valueOf(shares: draft.quote.shares, in: venue)
            guard try await freshQuote.shares.units >= draft.quote.shares.units else { throw YieldError.notEnoughShares }
            guard try await valueRead >= minimum.units else { throw VaultServiceError.priceMoved }
            call = try DeFindexCalls.withdraw(vault: venue.id, from: draft.drawer.address, shares: draft.quote.shares.units, minimumOut: minimum.units)
            shown = SignedTerms(
                action: .withdraw, contract: venue.id, authorizer: draft.drawer.address, assetIn: venue.id, amountIn: draft.quote.shares.units,
                assetOut: venue.asset.contract, minimumOut: minimum.units, route: [], deadline: nil
            )
        }
        let now = UInt64(Date().timeIntervalSince1970)
        try BoundsCheck.verify(shown: shown, signed: try adapter.terms(of: call), quotedOut: draft.quote.expectedOut?.units, now: now)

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
            let prepared = PreparedVault(draft: draft, integration: integration)
            // La trace de « Check again » d'abord : si elle ne se construit pas, rien n'a encore été signé.
            _ = try Self.trace(of: prepared, integration: integration, asset: venue.asset.contract)
            return prepared
        } catch {
            // La simulation du Main account exécute l'appel : un refus du vault a un nom.
            throw DeFindexAdapter.yieldError(for: error) ?? error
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

    /// La trace de « Check again » : un dépôt envoie l'actif du tiroir au vault ; un retrait le fait revenir du vault au
    /// tiroir (`eventSender`), pour les unités exactes du devis (« All » en a 7 décimales, que le clavier USDC à 2
    /// refuserait). Le nonce reste celui du tiroir.
    static func trace(of prepared: PreparedVault, integration: PreparedIntegrationCall, asset: String) throws -> PaymentTrace {
        let draft = prepared.draft
        let units = try draft.action == .withdraw ? draft.quote.expectedOut?.units : SwapUnits.units(of: draft.amount, asset: draft.vault.asset)
        guard let units, units > 0, let whole = UInt64(exactly: units) else { throw YieldError.amountTooSmall }
        var trace = integration.trace(token: asset, destination: draft.vault.id, units: whole)
        if draft.action == .withdraw {
            trace.eventSender = draft.vault.id
            trace.eventRecipient = draft.drawer.address
        }
        return trace
    }

    func trace(for signed: SignedVault) throws -> PaymentTrace {
        guard let integration = signed.prepared.integration else { throw VaultServiceError.unknownDrawer(signed.prepared.draft.drawer.id) }
        return try Self.trace(of: signed.prepared, integration: integration, asset: try vault().1.asset.contract)
    }

    func submit(_ signed: SignedVault, onProgress: @escaping (PaymentProgress) -> Void) async throws -> VaultReceipt {
        let prepared = signed.prepared
        guard let integration = prepared.integration, let approval = signed.approval else {
            throw VaultServiceError.unknownDrawer(prepared.draft.drawer.id)
        }
        let venue = try vault().1
        let trace = try Self.trace(of: prepared, integration: integration, asset: venue.asset.contract)
        let hash = try await integrations.submit(integration, signed: approval, trace: trace, fee: try await session.feeAccount(payer), onProgress: onProgress)
        let value = try? await client.transactionReturnValue(hash)
        let receipt = VaultReceipt(
            summary: VaultSummary(prepared.draft), transactionHash: hash, sentAt: .now,
            explorerURL: explorerURL(transactionHash: hash),
            shares: prepared.draft.action == .deposit ? value.flatMap(DeFindexAdapter.mintedShares).map(SwapUnits.amount(fromUnits:)) : prepared.draft.quote.sharesAmount,
            received: prepared.draft.action == .withdraw ? value.flatMap(DeFindexAdapter.withdrawnAmount).map(SwapUnits.amount(fromUnits:)) : nil
        )
        if let account = session.wallet.account?.address, let label = vaultConfig?.label {
            session.recordActivity(receipt.activityRecord(vault: venue.id, label: label), account: account)
        }
        return receipt
    }

    /// Comme Envoyer : l'opération en attente se vérifie par le nonce de son autorisation. Partie : sa ligne d'historique.
    func check(_ trace: PaymentTrace) async throws -> PaymentCheck {
        let pending = session.wallet.pendingSend
        let result = try await drawers.check(trace)
        if case .sent(let hash) = result, let pending, let summary = VaultSummary(pending, network: config.network),
           let account = session.wallet.account?.address, let label = vaultConfig?.label {
            let value = try? await client.transactionReturnValue(hash)
            let receipt = VaultReceipt(
                summary: summary, transactionHash: hash, sentAt: pending.signedAt, explorerURL: explorerURL(transactionHash: hash),
                shares: summary.action == .deposit ? value.flatMap(DeFindexAdapter.mintedShares).map(SwapUnits.amount(fromUnits:)) : summary.shares,
                received: summary.action == .withdraw ? value.flatMap(DeFindexAdapter.withdrawnAmount).map(SwapUnits.amount(fromUnits:)) : nil
            )
            session.recordActivity(receipt.activityRecord(vault: trace.destination, label: label), account: account)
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

extension ChainVaultService {
    /// Le service d'un pot à positions : vault DeFindex, prêt XOXNO, Sentora, Solv.
    static func service(_ mark: ChimpPotProtocol, session: AppSession) -> any VaultService {
        switch mark {
        case .xoxno, .xoxnoXLM: ChainLendingService(session: session, mark: mark)
        case .sentora: ChainSentoraService(session: session)
        case .solv: ChainSolvService(session: session)
        default: ChainVaultService(session: session, mark: mark)
        }
    }

    /// Le service du lieu d'une opération en attente (son vault, `PendingSend.recipient`) : celui qui écrit sa ligne
    /// d'historique quand elle se révèle partie. Le Wallet et l'Activity reprennent ainsi la même que Grow.
    static func resuming(_ pending: PendingSend, session: AppSession) -> any VaultService {
        service(session.config.potMark(place: pending.recipient, assetCode: SendAsset(rawValue: pending.asset)?.code), session: session)
    }
}
