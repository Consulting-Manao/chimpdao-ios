import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 3, étape 3 : le registre compare les vrais adaptateurs Soroswap et Aquarius (réponses du testnet du
/// 2026-10-14 rejouées, celles de leurs propres tests) et garde le meilleur ; si l'un ne répond pas, l'autre sert et la
/// panne est rendue. Pour 10 XLM : Soroswap 1,0619368 USDC, Aquarius 4,4560433 USDC (les prix du testnet n'ont aucun sens).
struct SwapComparisonTests {
    private let config = IntegrationConfig.testnet
    private let xlm = IntegrationAsset(code: "XLM", contract: Fixture.xlmSAC)
    private let usdc = IntegrationAsset(code: "USDC", contract: Fixture.usdcSAC)

    /// Le testnet rejoué, par contrat : Soroswap (router, factory, paire) répond par fonction, Aquarius par son script.
    private func testnetReader() throws -> ScriptedReader {
        let aquarius = try #require(AquariusAdapterTests.testnetReader().script)
        let reader = ScriptedReader()
        reader.replies = try SoroswapAdapterTests.testnetReplies()
        reader.script = { [routerAquarius = config.aquarius!.router] contract, function, arguments in
            contract == routerAquarius ? try aquarius(contract, function, arguments) : nil
        }
        return reader
    }

    private var soroswapContracts: Set<String> { [config.soroswap!.router, config.soroswap!.factory] }

    private func registry(_ reader: ScriptedReader) -> IntegrationRegistry {
        IntegrationRegistry(swapAdapters: [
            SoroswapAdapter(contracts: config.soroswap!, reader: reader),
            AquariusAdapter(contracts: config.aquarius!, hub: usdc.contract, reader: reader),
        ])
    }

    private var request: SwapRequest { SwapRequest(assetIn: xlm, assetOut: usdc, amountIn: 100_000_000) }

    @Test("Les deux répondent : Aquarius gagne, les deux devis sont gardés ; si l'un est en panne l'autre sert et la panne est rendue ; les deux en panne : pas de devis, deux pannes")
    func bestAndOutages() async throws {
        let reader = try testnetReader()
        let comparison = await registry(reader).bestQuote(request)
        #expect(comparison.best?.protocolID == "aquarius")
        #expect(comparison.best?.amountOut == 44_560_433)
        #expect(comparison.quotes.map(\.amountOut) == [10_619_368, 44_560_433])
        #expect(comparison.answered == ["soroswap", "aquarius"])
        #expect(comparison.failures.isEmpty)
        // Même tolérance pour tous : le meilleur devis est aussi le meilleur minimum reçu.
        #expect(Slippage.minimum(of: 44_560_433, basisPoints: 50) > Slippage.minimum(of: 10_619_368, basisPoints: 50))

        reader.unreachable = [config.aquarius!.router]
        let soroswapOnly = await registry(reader).bestQuote(request)
        #expect(soroswapOnly.best?.protocolID == "soroswap")
        #expect(soroswapOnly.answered == ["soroswap"])
        #expect(soroswapOnly.failures.map(\.protocolID) == ["aquarius"])

        reader.unreachable = soroswapContracts
        let aquariusOnly = await registry(reader).bestQuote(request)
        #expect(aquariusOnly.best?.protocolID == "aquarius")
        #expect(aquariusOnly.failures.map(\.protocolID) == ["soroswap"])

        reader.unreachable = soroswapContracts.union([config.aquarius!.router])
        let none = await registry(reader).bestQuote(request)
        #expect(none.best == nil)
        #expect(none.failures.map(\.protocolID) == ["soroswap", "aquarius"])
        #expect(none.answered.isEmpty)
    }

    @Test("Devis corrompu chez Aquarius : écarté (Soroswap sert, Aquarius signalé) ; seul : aucun prix, erreur dédiée")
    func corruptedQuoteNeverShown() async throws {
        // Le devis du défaut de Swift 6.3 : 14,57 millions d'USDC pour 10 XLM.
        let reader = try testnetReader()
        let base = try #require(reader.script)
        reader.script = { contract, function, arguments in
            function == "estimate_swap" ? ContractArgument.u128(14_571_967_060_779) : try base(contract, function, arguments)
        }
        let comparison = await registry(reader).bestQuote(request)
        #expect(comparison.best?.protocolID == "soroswap")
        #expect(comparison.best?.amountOut == 10_619_368)
        #expect(comparison.quotes.map(\.protocolID) == ["soroswap"], "Le devis corrompu n'est jamais un devis")
        #expect(comparison.failures.map(\.protocolID) == ["aquarius"])
        #expect((comparison.failures.first?.error as? SwapError) == .implausibleQuote)

        reader.unreachable = soroswapContracts
        let none = await registry(reader).bestQuote(request)
        #expect(none.best == nil)
        #expect(none.failures.contains { ($0.error as? SwapError) == .implausibleQuote })
    }

    @Test("Devis Aquarius → appel au minimum, bornes = écran, arbre déclaré pour le Main et pour une Pocket")
    func aquariusQuoteToTree() async throws {
        let reader = try testnetReader()
        let quote = try #require(await registry(reader).bestQuote(request).best)
        let adapter = AquariusAdapter(contracts: config.aquarius!, hub: usdc.contract, reader: reader)
        let minimum = Slippage.minimum(of: quote.amountOut, basisPoints: 50)
        for authorizer in [CallAuthorizer.account(Fixture.account),
                           .pocket("CCGYGX2HBP464WZWXHHFOMS25CMIBKH3PUKOKRESOM3Z2W4UJRLLJ72Q")] {
            let call = try adapter.swapCall(for: quote, minimumOut: minimum, authorizer: authorizer.address, now: 0)
            let shown = SignedTerms(
                action: .swap, contract: config.aquarius!.router, authorizer: authorizer.address, assetIn: xlm.contract,
                amountIn: 100_000_000, assetOut: usdc.contract, minimumOut: minimum, route: quote.route, deadline: nil
            )
            try BoundsCheck.verify(shown: shown, signed: try adapter.terms(of: call), quotedOut: quote.amountOut, now: 0)
            let trees = try DeclaredInvocations.build(root: call, authorizers: [authorizer], shape: adapter.authShape(for: quote))
            #expect(trees.count == 1)
            #expect(trees[0].invocation.subInvocations.count == 1) // pool.swap, sous lequel la prise
        }
    }
}
