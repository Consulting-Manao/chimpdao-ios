import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 1, étape 5 : le registre compare les adaptateurs (factices ici ; les vrais sont dans `SwapComparisonTests`).
struct IntegrationRegistryTests {
    private let xlm = IntegrationAsset(code: "XLM", contract: Fixture.xlmSAC)
    private let usdc = IntegrationAsset(code: "USDC", contract: Fixture.usdcSAC)

    private struct Unavailable: Error {}

    private var request: SwapRequest { SwapRequest(assetIn: xlm, assetOut: usdc, amountIn: 100_000_000) }

    @Test("Registre : à égalité le premier protocole enregistré ; un protocole indisponible est rendu (jamais avalé) et l'autre devis reste, une route introuvable n'est ni devis ni panne ; un devis à 0 est ignoré")
    func bestRoute() async throws {
        // À égalité, le premier protocole enregistré
        do {
            let registry = IntegrationRegistry(swapAdapters: [
                MockSwapAdapter(id: "first", name: "First", numerator: 1, denominator: 2),
                MockSwapAdapter(id: "second", name: "Second", numerator: 1, denominator: 2),
            ])
            #expect(await registry.bestQuote(request).best?.protocolID == "first")
        }
        // Protocole indisponible : sa panne est rendue (jamais avalée), l'autre devis reste ; route introuvable : ni devis ni panne
        do {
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
        // Devis à 0 ignoré
        do {
            let registry = IntegrationRegistry(swapAdapters: [MockSwapAdapter(id: "zero", name: "Zero", numerator: 0, denominator: 1)])
            #expect(await registry.bestQuote(request).best == nil)
        }
    }
}
