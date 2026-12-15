import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Le Wallet lit tous les soldes d'un tiroir en une seule requête (`SACClient.balances`) au lieu d'une simulation par
/// actif : sur testnet, contre la vraie chaîne, ce qu'elle rend est exactement ce que rend `balance` pour chaque actif,
/// ceux qu'il détient comme ceux qu'il n'a jamais détenus (pas d'entrée : zéro). Le détenteur est la réserve de prêt de
/// XOXNO, qui détient de l'XLM et de l'USDC. Lecture seule ; lancer avec `TEST_RUNNER_CHIMP_TESTNET=1`.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CHIMP_TESTNET"] == "1"))
struct WalletBalanceReadStory {
    @Test("Les soldes d'un tiroir en une requête sont ceux de la simulation de chaque actif")
    func oneRequestMatchesTheSimulations() async throws {
        let config = ChimpNetworkConfig.testnet
        let sac = SACClient(client: SorobanClient(config: config))
        let source = try Account(accountId: config.legacyDeployer, sequenceNumber: 0)
        let holder = try #require(config.integrations?.xoxno?.pool)
        let tokens = try SACClient.stellarAssets(config: config).map(\.contract)

        let batched = try await sac.balances(tokens: tokens, holder: holder, source: source)
        var simulated: [Decimal?] = []
        for token in tokens { simulated.append(try await sac.balance(token: token, holder: holder, source: source)) }

        #expect(batched == simulated)
        #expect(batched.contains { ($0 ?? 0) > 0 })
        #expect(batched.contains(0))
    }
}
