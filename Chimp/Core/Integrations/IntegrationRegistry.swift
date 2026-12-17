import Foundation

/// Le registre des protocoles d'échange (`protocolById` du terminal, `registry/protocols.ts`) et le choix de la
/// meilleure route entre eux (D2). Chaque panne est rendue avec le résultat, pour que l'écran puisse dire « protocole
/// indisponible » au lieu de montrer une liste incomplète comme si elle était entière.
struct IntegrationRegistry {
    let swapAdapters: [any SwapAdapter]

    /// Un protocole qui n'a pas répondu.
    struct Failure {
        let protocolID: String
        let error: Error
    }

    /// Les devis de chaque protocole et le meilleur d'entre eux.
    struct QuoteComparison {
        /// Le devis qui rend la plus grande quantité ; à égalité, le premier protocole enregistré. Le minimum signé est ce
        /// devis moins la même tolérance pour tous (`Slippage.minimum`, croissant) : c'est aussi le meilleur minimum reçu.
        let best: SwapQuote?
        /// Tous les devis obtenus, dans l'ordre d'enregistrement.
        let quotes: [SwapQuote]
        /// Les protocoles sans route ne sont pas des pannes : ils n'apparaissent ni ici ni dans `quotes`.
        let failures: [Failure]
        /// Les protocoles qui ont répondu (avec un devis ou sans route), dans l'ordre d'enregistrement : ceux qui ont
        /// vraiment été comparés.
        let answered: [String]
    }

    func swapAdapter(id: String) -> (any SwapAdapter)? {
        swapAdapters.first { $0.id == id }
    }

    /// Demande un devis à chaque protocole d'échange et garde le meilleur (« meilleure route retenue », D2). Un devis à 0
    /// ou d'une autre demande est ignoré. Les protocoles sont interrogés en même temps ; le résultat ne dépend que de
    /// l'ordre d'enregistrement.
    func bestQuote(_ request: SwapRequest) async -> QuoteComparison {
        let tasks = swapAdapters.map { adapter in Task { try await adapter.quote(request) } }
        var quotes: [SwapQuote] = []
        var failures: [Failure] = []
        var answered: [String] = []
        for (adapter, task) in zip(swapAdapters, tasks) {
            do {
                if let quote = try await task.value, quote.request == request, quote.amountOut > 0 {
                    quotes.append(quote)
                }
                answered.append(adapter.id)
            } catch {
                failures.append(Failure(protocolID: adapter.id, error: error))
            }
        }
        let best = quotes.reduce(nil) { (best: SwapQuote?, quote) in
            guard let best else { return quote }
            return quote.amountOut > best.amountOut ? quote : best
        }
        return QuoteComparison(best: best, quotes: quotes, failures: failures, answered: answered)
    }
}
