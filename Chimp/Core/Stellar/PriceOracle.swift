import Foundation
import stellarsdk

/// Prix en dollars des actifs, pour le total du Wallet. Portage de `usdRates` et `netWorthIn` du terminal.
protocol PriceOracle: Sendable {
    /// Prix en USD de chaque code demandé. **Un code absent n'a pas pu être lu** : jamais de prix inventé, et
    /// l'appelant n'affiche alors pas de total partiel (il revient aux montants par actif, décision du 2026-09-29).
    func usdPrices(for codes: Set<String>) async -> [String: Decimal]
}

/// Oracles Reflector (SEP-40) sur **mainnet**, en lecture seule : de simples simulations de `lastprice`, avec un compte
/// source construit localement (séquence 0), jamais lu ni utilisé pour envoyer quoi que ce soit.
/// Prix gardés en mémoire 5 minutes (l'échantillonnage des flux) ; un échec n'est jamais gardé.
final class ReflectorPriceOracle: PriceOracle {
    /// Un seul lecteur pour toute l'app : son cache de prix sert à tous les écrans au lieu d'être perdu à chaque écran.
    static let shared = ReflectorPriceOracle()

    private let config: PriceOracleConfig
    private let server: SorobanServer
    private let now: () -> ContinuousClock.Instant
    private var cache: (at: ContinuousClock.Instant, prices: [String: Decimal])?
    /// La lecture en cours de chaque code : le Wallet et les contextes de Grow qui demandent le même prix au même moment
    /// n'en font qu'une.
    private var inFlight: [String: Task<Decimal?, Never>] = [:]

    init(config: PriceOracleConfig = .reflector, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.config = config
        self.now = now
        // Session partagée de l'app : connexions réutilisées.
        server = SorobanServer(endpoint: config.rpc.absoluteString, urlSession: SorobanClient.session)
    }

    func usdPrices(for codes: Set<String>) async -> [String: Decimal] {
        let wanted = Set(codes.map { $0.uppercased() }).subtracting(config.neverPriced)
        var have = cache.flatMap { now() - $0.at < config.cacheDuration ? $0.prices : nil } ?? [:]
        for code in wanted where config.stableUSD.contains(code) || code == "USD" { have[code] = 1 }
        if wanted.allSatisfy({ have[$0] != nil }) { return have.filter { wanted.contains($0.key) } }

        // `usdRates` : le flux CEX & DEX d'abord, puis le flux FX (codes de devises). Chaque échec donne « pas de prix ».
        let reads = wanted.filter { have[$0] == nil }.map { code in
            let read = inFlight[code] ?? Task {
                if let price = try? await lastPrice(feed: config.cexFeed, code: code) { return price }
                return try? await lastPrice(feed: config.fxFeed, code: code)
            }
            inFlight[code] = read
            return (code, read)
        }
        for (code, read) in reads {
            if let price = await read.value { have[code] = price }
            inFlight[code] = nil
        }
        cache = (now(), have)
        return have.filter { wanted.contains($0.key) }
    }

    /// `lastprice(Asset::Other(code))` sur un flux, en dollars (`nil` : le flux n'a pas de prix pour ce code).
    private func lastPrice(feed: String, code: String) async throws -> Decimal? {
        let source = try Account(accountId: config.simulationSource, sequenceNumber: 0)
        let operation = try InvokeHostFunctionOperation.forInvokingContract(
            contractId: feed, functionName: "lastprice", functionArguments: [Self.assetArgument(code)]
        )
        let deadline = UInt64(Date().timeIntervalSince1970) + SorobanClient.transactionTimeout
        let transaction = try Transaction(
            sourceAccount: source, operations: [operation], memo: Memo.none,
            preconditions: TransactionPreconditions(timeBounds: TimeBounds(minTime: 0, maxTime: deadline))
        )
        switch await server.simulateTransaction(simulateTxRequest: SimulateTransactionRequest(transaction: transaction)) {
        case .success(let response):
            if let failure = SorobanClient.failure(of: response) { throw failure }
            guard let value = response.results?.first?.value else { throw StellarError.noReturnValue("lastprice") }
            return Self.price(from: value, decimals: config.decimals)
        case .failure(let error):
            throw StellarError.rpc(SorobanClient.describe(error))
        }
    }

    /// SEP-40 `Asset::Other(Symbol(code))` : tous les codes des deux flux sont des symboles.
    static func assetArgument(_ code: String) -> SCValXDR {
        .vec([.symbol("Other"), .symbol(code)])
    }

    /// `Option<PriceData { price: i128, timestamp: u64 }>` → prix en dollars. `None`, une forme inattendue ou un prix
    /// nul ou négatif donnent `nil`, comme `lastPrice` du terminal (`price > 0n ? price : null`).
    static func price(from value: SCValXDR, decimals: Int) -> Decimal? {
        guard case .map(let entries) = value,
              let entry = entries?.first(where: { if case .symbol("price") = $0.key { true } else { false } }),
              case .i128(let parts) = entry.val else { return nil }
        let raw = SACClient.decimal(parts)
        guard raw > 0 else { return nil }
        return raw / pow(Decimal(10), decimals)
    }
}

/// `netWorthIn` (`prices.ts`) en dollars : somme **exacte** des avoirs × prix, tronquée au centime.
/// `nil` si un avoir non nul n'a pas de prix : « a total that quietly skips a holding is a lie ».
enum NetWorth {
    static func usd(_ holdings: [(code: String, amount: Decimal)], prices: [String: Decimal]) -> Decimal? {
        var total = Decimal(0)
        for holding in holdings where holding.amount != 0 {
            guard let price = prices[holding.code.uppercased()] else { return nil }
            total += holding.amount * price
        }
        return truncatedToCents(total)
    }

    /// Tronque vers zéro au centime (`fromUnits(…, 2)` du terminal coupe, il n'arrondit pas).
    static func truncatedToCents(_ value: Decimal) -> Decimal {
        var input = value
        var result = Decimal()
        NSDecimalRound(&result, &input, 2, value < 0 ? .up : .down)
        return result
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Prix fixes (catalogue, simulateur, tests) : XLM à 0,25 $.
struct MockPriceOracle: PriceOracle {
    var prices: [String: Decimal] = ["XLM": Decimal(string: "0.25")!, "USDC": 1]

    func usdPrices(for codes: Set<String>) async -> [String: Decimal] {
        prices.filter { codes.contains($0.key) }
    }
}
#endif
