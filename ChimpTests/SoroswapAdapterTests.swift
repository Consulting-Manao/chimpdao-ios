import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Le RPC rejoué, partagé par les histoires des intégrations : chaque lecture est notée dans `calls`. `unreachable`
/// (contrats qui ne répondent pas) passe en premier, puis `script` (il voit le contrat, la fonction et les arguments),
/// puis `replies` par fonction ; sans réponse, une erreur.
final class ScriptedReader: ContractReading {
    var replies: [String: Result<SCValXDR, Error>] = [:]
    var script: ((_ contract: String, _ function: String, _ arguments: [SCValXDR]) throws -> SCValXDR?)?
    var unreachable: Set<String> = []
    private(set) var calls: [String] = []

    func readValue(contract: String, function: String, arguments: [SCValXDR]) async throws -> SCValXDR {
        calls.append(function)
        if unreachable.contains(contract) { throw StellarError.rpc("timeout") }
        if let value = try script?(contract, function, arguments) { return value }
        guard let reply = replies[function] else { throw StellarError.rpc("no scripted reply for \(function)") }
        return try reply.get()
    }
}

/// Tranche 2, phase 2, étape 1 : l'adaptateur Soroswap réel, avec des réponses du RPC rejouées.
/// Valeurs lues sur testnet le 2026-10-14 (simulations, rien de signé) : 10 XLM → 1,0619368 USDC, paire XLM/USDC
/// `CCBX3NZT…`, `token_0` = USDC, réserves 418 214,94 USDC / 3 926 403,27 XLM.
struct SoroswapAdapterTests {
    private let contracts = IntegrationConfig.testnet.soroswap!
    private let xlm = IntegrationAsset(code: "XLM", contract: Fixture.xlmSAC)
    private let usdc = IntegrationAsset(code: "USDC", contract: Fixture.usdcSAC)
    private let account = Fixture.account
    static let pair = "CCBX3NZTCQLQFSPG7HBOKL4P2RVPOPVFHDNRTOSCCJWBTPL2GHEH7RQS"

    private static func amounts(_ values: [Int128]) -> SCValXDR {
        .vec(values.map { ContractArgument.i128($0) })
    }

    /// Le testnet du 2026-10-14, par fonction ; `SwapComparisonTests` s'en sert pour Soroswap.
    static func testnetReplies() throws -> [String: Result<SCValXDR, Error>] {
        [
            "pair_exists": .success(.bool(true)),
            "router_get_amounts_out": .success(amounts([100_000_000, 10_619_368])),
            "router_pair_for": .success(try ContractArgument.address(pair)),
            "token_0": .success(try ContractArgument.address(Fixture.usdcSAC)),
            "get_reserves": .success(amounts([4_182_149_447_905, 39_264_032_674_308])),
        ]
    }

    private func testnetReader() throws -> ScriptedReader {
        let reader = ScriptedReader()
        reader.replies = try Self.testnetReplies()
        return reader
    }

    private var request: SwapRequest { SwapRequest(assetIn: xlm, assetOut: usdc, amountIn: 100_000_000) }

    @Test("Devis : quantité du router, route directe, paire vérifiée et lue une seule fois, impact sur les réserves (30 pb, les frais)")
    func quote() async throws {
        let reader = try testnetReader()
        let adapter = SoroswapAdapter(contracts: contracts, reader: reader)
        let quote = try #require(try await adapter.quote(request))
        #expect(quote.protocolID == "soroswap")
        #expect(quote.amountOut == 10_619_368)
        #expect(quote.route == [xlm.contract, usdc.contract])
        #expect(quote.firstHopVenue == Self.pair)
        #expect(quote.priceImpactBasisPoints == 30)

        _ = try await adapter.quote(SwapRequest(assetIn: usdc, assetOut: xlm, amountIn: 10_000_000))
        #expect(reader.calls.filter { $0 == "router_pair_for" }.count == 1)
        #expect(reader.calls.filter { $0 == "token_0" }.count == 1)
        #expect(reader.calls.filter { $0 == "router_get_amounts_out" }.count == 2)
    }

    @Test("Pas de devis : prix meilleur que les réserves, paire étrangère, paire absente ou pool vide, montant nul ; une panne réseau remonte")
    func noQuote() async throws {
        let reader = try testnetReader()
        // 10 XLM → 10 000 USDC, alors que les réserves en donnent ~1,065 USDC.
        reader.replies["router_get_amounts_out"] = .success(Self.amounts([100_000_000, 100_000_000_000]))
        await #expect(throws: SwapError.implausibleQuote) {
            _ = try await SoroswapAdapter(contracts: contracts, reader: reader).quote(request)
        }

        let foreign = try testnetReader()
        foreign.replies["token_0"] = .success(try ContractArgument.address(CetesAssetTests.cetes))
        await #expect(throws: ContractArgument.ArgumentError.self) {
            _ = try await SoroswapAdapter(contracts: contracts, reader: foreign).quote(request)
        }

        for code in [509, 409, 205, 511] {
            let reader = try testnetReader()
            reader.replies["router_get_amounts_out"] = .failure(StellarError.simulationFailed("HostError: Error(Contract, #\(code))"))
            #expect(try await SoroswapAdapter(contracts: contracts, reader: reader).quote(request) == nil)
        }
        let down = try testnetReader()
        down.replies["router_get_amounts_out"] = .failure(StellarError.rpc("timeout"))
        await #expect(throws: StellarError.rpc("timeout")) {
            _ = try await SoroswapAdapter(contracts: contracts, reader: down).quote(request)
        }

        let idle = try testnetReader()
        let adapter = SoroswapAdapter(contracts: contracts, reader: idle)
        #expect(try await adapter.quote(SwapRequest(assetIn: xlm, assetOut: usdc, amountIn: 0)) == nil)
        #expect(try await adapter.quote(SwapRequest(assetIn: xlm, assetOut: xlm, amountIn: 1)) == nil)
        #expect(idle.calls.isEmpty)
    }

    @Test("Pas de paire XLM/CETES chez Soroswap : pas de route (jamais une panne), le router n'est pas appelé")
    func noPair() async throws {
        var exists = false
        let reader = ScriptedReader()
        reader.script = { _, function, _ in
            if function == "pair_exists" { return .bool(exists) }
            // Ce que rend vraiment le router pour une paire absente (XLM/CETES, testnet, 2026-10-15).
            throw StellarError.simulationFailed("HostError: Error(Storage, MissingValue) … [\"contract call failed\", get_reserves, []]")
        }
        let adapter = SoroswapAdapter(contracts: contracts, reader: reader)
        let request = SwapRequest(assetIn: xlm, assetOut: IntegrationAsset(code: "CETES", contract: CetesAssetTests.cetes), amountIn: 10_000_000)
        #expect(try await adapter.quote(request) == nil)
        #expect(reader.calls == ["pair_exists"])
        exists = true
        await #expect(throws: StellarError.self) { try await adapter.quote(request) }
    }

    @Test("Appel, forme et bornes : swap_exact_tokens_for_tokens au nom de l'autorisateur, échéance + 300 s, prise vers la paire")
    func callShapeTerms() async throws {
        let adapter = SoroswapAdapter(contracts: contracts, reader: try testnetReader())
        let quote = try #require(try await adapter.quote(request))
        let call = try adapter.swapCall(for: quote, minimumOut: 10_566_271, authorizer: account, now: 1_000)
        #expect(call == (try SoroswapCalls.swap(
            router: contracts.router, amountIn: 100_000_000, minimumOut: 10_566_271, path: [xlm.contract, usdc.contract], to: account, deadline: 1_300
        )))
        let terms = try adapter.terms(of: call)
        #expect(terms.minimumOut == 10_566_271)
        #expect(terms.deadline == 1_300)
        let invocation = try IntegrationCallClient.declaredInvocation(call: call, authorizer: .account(account), shape: adapter.authShape(for: quote))
        #expect(try XDREncoder.encode(invocation.subInvocations[0])
                == XDREncoder.encode(try TokenShape.transfer(token: xlm.contract, from: account, to: Self.pair, units: 100_000_000).invocation()))
    }

    @Test("Refus des contrats Soroswap traduits : minimum non atteint, échéance passée, pas de paire, liquidité ; le reste remonte tel quel")
    func errorMapping() {
        #expect(SoroswapAdapter.swapError(for: StellarError.simulationFailed("Error(Contract, #507)")) == .slippageExceeded)
        #expect(SoroswapAdapter.swapError(for: StellarError.submitFailed("Error(Contract, #407)")) == .slippageExceeded)
        #expect(SoroswapAdapter.swapError(for: StellarError.simulationFailed("HostError: Error(Contract, #503)")) == .deadlineExpired)
        #expect(SoroswapAdapter.swapError(for: StellarError.transactionFailed(hash: "h", detail: "Error(Contract, #509)")) == .noRoute)
        #expect(SoroswapAdapter.swapError(for: StellarError.simulationFailed("Error(Contract, #302)")) == .insufficientLiquidity)
        #expect(SoroswapAdapter.swapError(for: StellarError.simulationFailed("Error(Contract, #301)")) == nil)
        #expect(SoroswapAdapter.swapError(for: StellarError.simulationFailed("Error(Contract, #5070)")) == nil)
        #expect(SoroswapAdapter.swapError(for: URLError(.timedOut)) == nil)
    }
}
