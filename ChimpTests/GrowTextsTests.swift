import Foundation
import Testing
@testable import ChimpDAO

/// Grow : ce que l'écran montre d'un pot en argent. Jamais arrondi vers le haut, jamais de « −0.00 », une baisse qui n'est
/// que l'arrondi d'un dépôt n'est pas une alerte, un bitcoin garde ses six décimales.
struct GrowTextsTests {
    private let us = Locale(identifier: "en_US")
    private let fr = Locale(identifier: "fr_FR")

    private func pot(
        _ mark: ChimpPotProtocol, value: String?, putIn: Decimal? = nil, state: GrowPot.State = .growing,
        basis: Decimal? = nil, price: Decimal? = nil
    ) -> GrowPot {
        GrowPot(
            mark: mark, drawerID: "main", drawerAddress: "C", asset: mark == .defindex ? .xlm : (mark == .xoxno ? .usdc : .cetes),
            state: state, value: value.flatMap { Decimal(string: $0) }, putIn: putIn, since: nil, basisPriceUSD: basis, priceUSD: price,
            withdrawableNow: nil
        )
    }

    @Test("Argent tronqué, jamais arrondi : montants de pot, SolvBTC à six décimales, pastille et tendance, pourcentage, dollars, valeur en USDC")
    func moneyIsTruncated() {
        let amounts: [(String, String)] = [("1820.409", "1,820.40"), ("0.999", "0.99"), ("500.849", "500.84")]
        for (input, expected) in amounts {
            #expect(GrowView.potNumber(Decimal(string: input)!, asset: .usdc, locale: us) == expected, "\(input)")
        }
        let french = GrowView.potNumber(Decimal(string: "1820.4")!, asset: .usdc, locale: fr)
        #expect(french == "1 820,40")
        #expect(!french.contains("\u{202F}") && !french.contains("\u{00A0}"), "Luckiest Guy n'a pas l'espace fine")

        // Pot Solv : 0,00046 SolvBTC n'est pas « 0,00 ».
        let solv = GrowPot(
            mark: .solv, drawerID: "main", drawerAddress: "C", asset: .solvbtc, state: .growing,
            value: Decimal(string: "0.000462379")!, putIn: nil, since: nil, basisPriceUSD: nil, priceUSD: nil, withdrawableNow: nil
        )
        #expect(GrowView.amount(solv.value!, pot: solv, locale: us) == "0.000462")
        #expect(GrowView.potNumber(Decimal(string: "0.000462")!, asset: .solvbtc, locale: fr) == "0,000462")

        // Un dépôt qui arrondit à 0 est un 0 neutre, un petit creux reste neutre, le rouge n'est que pour une vraie baisse.
        let up = pot(.defindex, value: "50.12", putIn: 50)
        #expect(GrowView.chip(up, locale: us) == "+0.12 XLM")
        #expect(GrowView.trend(up) == .up)
        let rounded = pot(.xoxno, value: "19.9999999", putIn: 20)
        #expect(GrowView.chip(rounded, locale: us) == "0 USDC")
        #expect(GrowView.trend(rounded) == .flat)
        let dip = pot(.xoxno, value: "19.97", putIn: 20)
        #expect(GrowView.chip(dip, locale: us) == "\u{2212}0.03 USDC")
        #expect(GrowView.trend(dip) == .flat, "−0,15 % : l'arrondi d'un dépôt, pas une alerte")
        #expect(GrowView.trend(pot(.xoxno, value: "19.5", putIn: 20)) == .down)
        #expect(GrowView.trend(pot(.etherfuse, value: "100", basis: 1, price: Decimal(string: "0.99999"))) == .flat)
        #expect(GrowView.trend(pot(.etherfuse, value: "100", basis: 1, price: Decimal(string: "0.98"))) == .down)
        #expect(GrowView.chip(pot(.defindex, value: "50"), locale: us) == nil)

        #expect(GrowView.percent(Decimal(string: "-0.001")!, locale: us) == "\u{2212}0.10%")
        #expect(GrowView.percent(0, locale: us) == "0.00%")
        #expect(GrowView.percent(Decimal(string: "-0.00001")!, locale: us) == "0.00%", "Jamais « −0.00% »")
        #expect(GrowView.dollars(Decimal(string: "5.689")!, locale: us) == "+$5.68")
        #expect(GrowView.dollars(Decimal(string: "-0.209")!, locale: us) == "\u{2212}$0.20")
        #expect(GrowView.dollars(0, locale: us) == "$0.00")
        #expect(GrowView.dollars(Decimal(string: "-0.004")!, locale: us) == "$0.00", "Jamais « −$0.00 »")

        // CETES : valeur en USDC au prix d'Etherfuse, tronquée ; le prix d'un CETES à quatre décimales.
        let price = StablebondPrice(code: "CETES", usd: Decimal(string: "0.0547")!, currency: "MXN", fiat: 1, asOf: .now)
        #expect(SavingsText.value(Decimal(string: "1820.4")!, price: price, locale: us) == "≈ 99.57 USDC")
        #expect(PotText.unitPrice(Decimal(string: "0.05471")!, locale: us) == "0.0547 USDC")
    }

    @Test("Tampon : vert pour un pot qui pousse, pas pour des CETES au prix testnet, un pot bloqué ou à renouveler")
    func stamp() {
        #expect(PotText.stamp(pot(.defindex, value: "1"), network: nil).positive)
        #expect(PotText.stamp(pot(.etherfuse, value: "1"), network: .testnet).positive == false)
        #expect(PotText.stamp(pot(.etherfuse, value: "1", state: .frozen), network: .testnet).positive == false)
        #expect(PotText.stamp(pot(.xoxno, value: nil, state: .needsRenewal), network: nil).positive == false)
    }
}
