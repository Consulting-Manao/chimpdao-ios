import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Deux vaults DeFindex côte à côte (le vault USDC de Meru, 2026-12-17) : un pot chacun, choisi par son actif, chacun avec
/// sa lecture, sa signature et son opération en attente. Jamais un repli silencieux sur le premier vault.
struct DeFindexVaultsStory {
    private static let usdcVault = VaultInfo(
        id: "CB2THYH3SMWJQJUIDTZ6IJU5GJHIIBVBI4SI5NCNBG6BPQJL6UJSWGKE", name: "DeFindex USDC",
        protocols: ["DeFindex", "Sentora", "Gami", "Blend", "Precept"], asset: .usdc, invested: 7_000_000, totalManaged: 7_580_000,
        mark: .defindexUSDC
    )

    @Test("Grow : le vault XLM et le vault USDC sont deux pots, chacun avec sa position et son actif ; le Wallet compte les deux ; une panne de l'un ne cache pas l'autre")
    func sideBySide() async throws {
        let main = MockReceiveDataSource.mainAddress
        let grow = GrowModel(service: MockVaultService(delay: .zero), places: [.defindexUSDC: MockVaultService(delay: .zero, vault: Self.usdcVault)])
        await grow.refresh()
        let pots = grow.pots.filter { $0.drawerAddress == main }
        #expect(pots.map(\.mark) == [.defindex, .defindexUSDC])
        #expect(pots.map(\.asset) == [.xlm, .usdc])
        #expect(grow.place(.defindexUSDC)?.vault?.id == Self.usdcVault.id && grow.place(.defindex)?.vault?.id == MockVaultService.vaultAddress)
        #expect(grow.positions.read[main] == [AssetAmount(code: "XLM", amount: Decimal(string: "50.12")!), AssetAmount(code: "USDC", amount: Decimal(string: "50.12")!)])
        #expect(grow.positionPots(drawerAddress: main).map(\.mark) == [.defindex, .defindexUSDC])
        #expect(grow.plantable.prefix(2) == [.defindex, .defindexUSDC])
        #expect(grow.rates[.defindex] == 0 && grow.rates[.defindexUSDC] == nil, "Seul le vault qui n'investit rien rapporte 0 %")

        let silent = GrowModel(
            service: MockVaultService(delay: .zero), places: [.defindexUSDC: MockVaultService(scenario: .vaultUnavailable, delay: .zero, vault: Self.usdcVault)]
        )
        await silent.refresh()
        #expect(silent.place(.defindexUSDC)?.phase == .unavailable && silent.phase == .loaded)
        #expect(silent.pots.map(\.mark) == [.defindex])
        #expect(!silent.positions.isComplete && silent.positions.read[main] == [AssetAmount(code: "XLM", amount: Decimal(string: "50.12")!)])
    }

    @Test("Mainnet : chaque pot ouvre le parcours de son lieu ; le pot USDC signe l'arbre déclaré de son vault et de l'USDC seulement ; une opération en attente reprend sur son vault, et « See my position » ouvre son pot")
    func signingAndResuming() throws {
        let config = ChimpNetworkConfig.mainnet
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        let vaults = try #require(config.integrations?.defindexVaults)
        let xlmVault = vaults[0].vault
        let meru = vaults[1].vault
        let usdc = try #require(try SACClient.stellarAssets(config: config).first { $0.code == "USDC" }?.contract)
        let pocket = "CDGWNZPBHLWML4Z4SFSFLO2NRYV6566CFRM2E5ZRZE74AIXO6FYCS437"

        let services = ChainVaultService.vaults(session: session)
        #expect(Set(services.keys) == [.defindex, .defindexUSDC])
        // Chaque pot ouvre le parcours de son lieu, dans Grow comme par « Add » et « Take out » de la page d'un tiroir.
        #expect((ChainVaultService.service(.defindexUSDC, session: session) as? ChainVaultService)?.mark == .defindexUSDC)
        #expect((ChainVaultService.service(.xoxno, session: session) as? ChainLendingService)?.mark == .xoxno)
        #expect((ChainVaultService.service(.xoxnoXLM, session: session) as? ChainLendingService)?.mark == .xoxnoXLM)
        #expect(ChainVaultService.service(.sentora, session: session) is ChainSentoraService)
        #expect(ChainVaultService.service(.solv, session: session) is ChainSolvService)
        let usdcPot = try #require(services[.defindexUSDC] as? ChainVaultService)
        #expect(usdcPot.adapter?.venues().map(\.id) == [meru])
        #expect(usdcPot.adapter?.venues().map(\.asset.contract) == [usdc])

        // 10 USDC de la Pocket vers le vault de Meru : `deposit` → `USDC.transfer(from → vault)`, rien d'autre.
        let shape = try #require(usdcPot.adapter).authShape()
        let deposit = try DeFindexCalls.deposit(vault: meru, from: pocket, units: 100_000_000)
        let declared = try IntegrationCallClient.declaredInvocation(call: deposit, authorizer: .pocket(pocket), shape: shape)
        #expect(try declared.subInvocations.map { try XDREncoder.encode($0) }
                == [try XDREncoder.encode(try TokenShape.transfer(token: usdc, from: pocket, to: meru, units: 100_000_000).invocation())])
        // Ni l'autre vault avec cette forme, ni ce vault avec la forme de l'autre.
        #expect(throws: DeclaredInvocations.DeclarationError.self) {
            try IntegrationCallClient.declaredInvocation(call: try DeFindexCalls.deposit(vault: xlmVault, from: pocket, units: 1), authorizer: .pocket(pocket), shape: shape)
        }
        let xlmShape = try #require((services[.defindex] as? ChainVaultService)?.adapter).authShape()
        #expect(throws: DeclaredInvocations.DeclarationError.self) {
            try IntegrationCallClient.declaredInvocation(call: deposit, authorizer: .pocket(pocket), shape: xlmShape)
        }

        // Une opération restée en attente sur le vault USDC (Wallet et Activity passent par `resuming`) : reprise sur lui.
        let pending = PendingSend(
            trace: PaymentTrace(token: usdc, from: pocket, destination: meru, units: 100_000_000, nonce: 1, preparedAtLedger: 1, expirationLedger: 121),
            recipient: meru, recipientName: "DeFindex USDC", drawerTitle: "Main account", asset: SendAsset.usdc.rawValue, amount: 10, signedAt: .now,
            vault: PendingVault(action: VaultAction.deposit.rawValue, vaultName: "DeFindex USDC", shares: nil, minimumReceived: nil)
        )
        let resumed = try #require(ChainVaultService.resuming(pending, session: session) as? ChainVaultService)
        #expect(resumed.mark == .defindexUSDC && resumed.adapter?.venues().map(\.id) == [meru])
        #expect(config.potMark(place: meru, assetCode: "USDC") == .defindexUSDC)
        #expect(config.potMark(place: xlmVault, assetCode: "XLM") == .defindex)
        let pool = try #require(config.integrations?.xoxno?.pool)
        #expect(config.potMark(place: pool, assetCode: "USDC") == .xoxno && config.potMark(place: pool, assetCode: "XLM") == .xoxnoXLM)
    }

    /// Revue de sécurité H3-b : « All » rend un montant à 7 décimales, que la trace relisait avec le clavier USDC à 2. Elle
    /// échouait après le tap : rien n'était envoyé, et l'écran accusait le réseau à chaque essai.
    @Test("Tout retirer du vault USDC : l'opération en attente garde les unités exactes que rend le vault, 7 décimales comprises")
    func withdrawingAllFromTheUSDCVault() throws {
        let config = ChimpNetworkConfig.mainnet
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        let usdc = try #require(try SACClient.stellarAssets(config: config).first { $0.code == "USDC" }?.contract)
        let pocket = "CDGWNZPBHLWML4Z4SFSFLO2NRYV6566CFRM2E5ZRZE74AIXO6FYCS437"
        let shape = try #require((ChainVaultService.vaults(session: session)[.defindexUSDC] as? ChainVaultService)?.adapter).authShape()

        let withdraw = try DeFindexCalls.withdraw(vault: Self.usdcVault.id, from: pocket, shares: 95_000_000, minimumOut: 99_623_839)
        let declared = try DeclaredAuthorization(
            authorizer: pocket, invocation: try IntegrationCallClient.declaredInvocation(call: withdraw, authorizer: .pocket(pocket), shape: shape),
            passphrase: config.passphrase, expirationLedger: 1120, nonce: 7
        )
        let integration = PreparedIntegrationCall(authorizer: .pocket(pocket), call: withdraw, declared: declared, approvers: Approvers(cards: [MockChipReader.secp256k1Key]))
        let quote = VaultQuote(
            action: .withdraw, amount: SwapUnits.amount(fromUnits: 100_123_456), shares: TokenAmount(95_000_000),
            expectedOut: TokenAmount(100_123_456), minimumOut: TokenAmount(99_623_839), all: true
        )
        let drawer = SendDrawer(id: "913", kind: .card(name: "Leaf", color: .leaf), address: pocket, balances: [:], usesPin: true)
        let prepared = PreparedVault(draft: VaultDraft(drawer: drawer, vault: Self.usdcVault, quote: quote, network: .mainnet), integration: integration)

        let trace = try ChainVaultService.trace(of: prepared, integration: integration, asset: usdc)
        #expect(trace.units == 100_123_456 && trace.nonce == 7 && trace.from == pocket)
        #expect(trace.eventSender == Self.usdcVault.id && trace.eventRecipient == pocket, "Le vault rend l'USDC à la Pocket")
    }
}
