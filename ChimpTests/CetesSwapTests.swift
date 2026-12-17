import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 5, étape 2 : swap USDC ↔ CETES sur la paire Soroswap `CD2TAYCQ…`, liquidité minuscule. Vecteurs lus
/// sur testnet le 2026-10-15 : réserves 50,0478335 USDC (`token_0`) / 6 724,4938573 CETES ; le router rend 131,3418012
/// CETES pour 1 USDC et 609,1200424 CETES pour 5 USDC.
struct CetesSwapTests {
    private let usdc = IntegrationAsset(code: "USDC", contract: Fixture.usdcSAC)
    private let cetes = IntegrationAsset(code: "CETES", contract: CetesAssetTests.cetes)
    private let pair = "CD2TAYCQZEY7U5CTUOV5QSGWHJNN4ZRPRUSMN2KRM2ZE6ZGX5TNU76H2"

    private var reader: ScriptedReader {
        let amounts = { (values: [Int128]) in SCValXDR.vec(values.map { ContractArgument.i128($0) }) }
        let reader = ScriptedReader()
        reader.script = { [pair = self.pair] _, function, arguments in
            switch function {
            case "pair_exists": return .bool(true)
            case "router_pair_for": return try ContractArgument.address(pair)
            case "token_0": return try ContractArgument.address(Fixture.usdcSAC)
            case "get_reserves": return amounts([500_478_335, 67_244_938_573])
            case "router_get_amounts_out":
                switch arguments.first.flatMap(ContractArgument.int128) ?? 0 {
                case 10_000_000: return amounts([10_000_000, 1_313_418_012])
                case 50_000_000: return amounts([50_000_000, 6_091_200_424])
                case let amountIn: throw StellarError.rpc("unscripted amount \(amountIn)")
                }
            default: throw StellarError.rpc("unscripted \(function)")
            }
        }
        return reader
    }

    @Test("USDC → CETES sur la paire minuscule : 1 USDC → 131,34 CETES à 2,24 % d'impact (frais compris), sous le seuil de 5 % ; 5 USDC → 609,12 CETES à 9,33 %, l'avertissement fort se déclenche (E3e, E4i)")
    func priceImpact() async throws {
        let adapter = SoroswapAdapter(contracts: IntegrationConfig.testnet.soroswap!, reader: reader)
        for (units, out, impact, warns) in [(10_000_000, 1_313_418_012, 224, false), (50_000_000, 6_091_200_424, 933, true)] as [(Int128, Int128, Int, Bool)] {
            let quote = try #require(try await adapter.quote(SwapRequest(assetIn: usdc, assetOut: cetes, amountIn: units)))
            #expect(quote.amountOut == out)
            #expect(quote.priceImpactBasisPoints == impact)
            #expect(Slippage.needsPriceImpactWarning(impact) == warns)
        }
    }
}
