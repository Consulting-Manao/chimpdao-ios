import Foundation
import Testing
@testable import ChimpDAO

/// Phase 7, étape 3 : le parcours du vault sur un marché de prêt XOXNO (service factice : Main a une position de
/// 25.0312 USDC). Retrait plafonné à ce qui peut sortir maintenant, « All » seulement si tout peut sortir, blocages.
struct LendingFlowTests {
    private func model(_ action: VaultAction, scenario: MockLendingService.Scenario = .normal) async -> VaultFlowModel {
        let service = MockLendingService(scenario: scenario, delay: .zero)
        let model = VaultFlowModel(service: service, action: action, timing: .immediate)
        await model.loadIfNeeded()
        return model
    }

    @Test("Retrait plafonné à ce qui peut sortir maintenant : « All » seulement si tout peut sortir (montant exact), sinon le plus qui sort est proposé et le reste est dit avant tout devis")
    func withdrawCapped() async throws {
        // Tout peut sortir : « All » retire toute la position, au montant exact
        do {
            let model = await model(.withdraw)
            #expect(model.isLending)
            #expect(model.withdrawableNow == MockLendingService.positionValue)
            model.setMax()
            await model.refreshQuote()
            #expect(model.withdrawAll)
            let quote = try #require(model.currentQuote)
            #expect(quote.expected == MockLendingService.positionValue && quote.minimum == MockLendingService.positionValue)
            #expect(model.canReview)
        }
        // Presque tout est prêté : le plus qui peut sortir est proposé (pas « All »), au-delà c'est dit avant tout devis
        do {
            let model = await model(.withdraw, scenario: .lentOut)
            #expect(model.withdrawableNow == MockLendingService.availableWhenLentOut)
            model.setAmount(10)
            #expect(model.amountIssue == .moreThanAvailableNow(available: MockLendingService.availableWhenLentOut, asset: .usdc))
            #expect(!model.canReview)
            model.setMax()
            await model.refreshQuote()
            #expect(!model.withdrawAll)
            #expect(model.amount.value == MockLendingService.availableWhenLentOut)
            #expect(model.amountIssue == nil)
            #expect(model.canReview)
        }
    }

    @Test("Blocages : pause = ni dépôt ni retrait, gel = plus de dépôt mais retraits possibles ; position à renouveler ou avec dette : aucun tiroir au retrait, le dépôt reste possible")
    func blocked() async throws {
        // Pause : ni dépôt ni retrait ; gel : plus de dépôt, retraits possibles
        do {
            let pausedDeposit = await model(.deposit, scenario: .paused)
            pausedDeposit.setAmount(1)
            await pausedDeposit.refreshQuote()
            #expect(pausedDeposit.isBlockedByMarket && !pausedDeposit.canReview)
            let pausedWithdraw = await model(.withdraw, scenario: .paused)
            #expect(pausedWithdraw.isBlockedByMarket)
            let frozenDeposit = await model(.deposit, scenario: .frozen)
            #expect(frozenDeposit.isBlockedByMarket)
            let frozenWithdraw = await model(.withdraw, scenario: .frozen)
            #expect(!frozenWithdraw.isBlockedByMarket)
            frozenWithdraw.setAmount(1)
            await frozenWithdraw.refreshQuote()
            #expect(frozenWithdraw.canReview)
        }
        // Position à renouveler ou avec dette : aucun tiroir proposé au retrait ; le dépôt reste possible
        do {
            for scenario in [MockLendingService.Scenario.needsRenewal, .hasDebt] {
                let withdraw = await model(.withdraw, scenario: scenario)
                #expect(withdraw.drawers.isEmpty)
                let deposit = await model(.deposit, scenario: scenario)
                #expect(!deposit.drawers.isEmpty)
            }
        }
    }

    @Test("Résumé d'une opération XOXNO gardée sur le téléphone : reconnue comme un prêt")
    func pendingKind() {
        var pending = PendingSend(
            trace: PaymentTrace(token: "usdc", from: "main", destination: MockLendingService.pool, units: 1, nonce: 1, preparedAtLedger: 1, expirationLedger: 121),
            recipient: MockLendingService.pool, recipientName: nil, drawerTitle: "Main account", asset: "usdc", amount: 1, signedAt: .now
        )
        pending.vault = PendingVault(action: "deposit", vaultName: "XOXNO USDC", shares: nil, minimumReceived: nil)
        #expect(VaultSummary(pending, network: .testnet)?.kind == .lending)
        #expect(VaultSummary(pending, network: .testnet)?.placeName == "XOXNO")
    }
}
