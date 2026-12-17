import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 1, étape 5 : protocoles d'adaptateur, registre (meilleure route, positions) et adaptateurs factices.
struct IntegrationRegistryTests {
    private let xlm = IntegrationAsset(code: "XLM", contract: "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC")
    private let usdc = IntegrationAsset(code: "USDC", contract: "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA")

    private struct Unavailable: Error {}

    private var request: SwapRequest { SwapRequest(assetIn: xlm, assetOut: usdc, amountIn: 100_000_000) }

    @Test("Meilleure route : la plus grande quantité reçue ; les autres devis sont gardés")
    func bestQuote() async throws {
        let registry = IntegrationRegistry(swapAdapters: [
            MockSwapAdapter(id: "first", name: "First", numerator: 106, denominator: 1000),
            MockSwapAdapter(id: "second", name: "Second", numerator: 446, denominator: 1000),
        ])
        let comparison = await registry.bestQuote(request)
        #expect(comparison.best?.protocolID == "second")
        #expect(comparison.best?.amountOut == 44_600_000)
        #expect(comparison.quotes.map(\.protocolID) == ["first", "second"])
        #expect(comparison.failures.isEmpty)
    }

    @Test("À égalité, le premier protocole enregistré")
    func tieKeepsFirst() async {
        let registry = IntegrationRegistry(swapAdapters: [
            MockSwapAdapter(id: "first", name: "First", numerator: 1, denominator: 2),
            MockSwapAdapter(id: "second", name: "Second", numerator: 1, denominator: 2),
        ])
        #expect(await registry.bestQuote(request).best?.protocolID == "first")
    }

    @Test("Protocole indisponible : sa panne est rendue (jamais avalée), l'autre devis reste ; route introuvable : ni devis ni panne")
    func failuresAreKept() async {
        var down = MockSwapAdapter(id: "down", name: "Down", numerator: 9, denominator: 1)
        down.failure = Unavailable()
        var empty = MockSwapAdapter(id: "empty", name: "Empty", numerator: 9, denominator: 1)
        empty.noRoute = true
        let registry = IntegrationRegistry(swapAdapters: [down, empty, MockSwapAdapter(id: "up", name: "Up", numerator: 1, denominator: 10)])
        let comparison = await registry.bestQuote(request)
        #expect(comparison.best?.protocolID == "up")
        #expect(comparison.failures.map(\.protocolID) == ["down"])
        #expect(comparison.failures.first?.error is Unavailable)
        #expect(comparison.answered == ["empty", "up"])

        let none = await IntegrationRegistry(swapAdapters: [down, empty]).bestQuote(request)
        #expect(none.best == nil)
        #expect(none.failures.count == 1)
    }

    @Test("Devis à 0 ignoré")
    func zeroQuoteIgnored() async {
        let registry = IntegrationRegistry(swapAdapters: [MockSwapAdapter(id: "zero", name: "Zero", numerator: 0, denominator: 1)])
        #expect(await registry.bestQuote(request).best == nil)
    }
}
