import Foundation
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 5, étape 6 : textes de F9, F10 et de la tuile CETES (maquettes du 2026-10-15).
struct SavingsTextTests {
    private let locale = Locale(identifier: "en_US")
    private let price = StablebondPrice(code: "CETES", usd: Decimal(string: "0.0547")!, currency: "MXN", fiat: 1, asOf: .now)

    @Test("Variation signée (moins typographique) ; valeur en USDC au prix d'Etherfuse, tronquée")
    func values() {
        #expect(SavingsText.change(Decimal(string: "0.0062")!, locale: locale) == "+0.62%")
        #expect(SavingsText.change(Decimal(string: "-0.011")!, locale: locale) == "\u{2212}1.10%")
        #expect(SavingsText.value(Decimal(string: "1820.4")!, price: price, locale: locale) == "≈ 99.57 USDC")
    }
}
