import Foundation
import Testing
@testable import ChimpDAO

/// Grow, étape 5 : les raccourcis de montant de G3.
struct GrowFlowTextsTests {
    @Test("Raccourcis : 10 · 50 · 100 qui tiennent dans le solde ; retrait : 10 · 50, sous ce qui peut sortir maintenant")
    func quickPicks() {
        #expect(VaultAmountView.quickPicks(deposit: true, available: 400, now: nil) == [10, 50, 100])
        #expect(VaultAmountView.quickPicks(deposit: true, available: 60, now: nil) == [10, 50])
        #expect(VaultAmountView.quickPicks(deposit: false, available: Decimal(string: "50.12")!, now: nil) == [10, 50])
        #expect(VaultAmountView.quickPicks(deposit: false, available: 50, now: 30) == [10], "Max met déjà ce qui peut sortir maintenant")
        #expect(VaultAmountView.quickPicks(deposit: false, available: 5, now: nil).isEmpty)
    }
}
