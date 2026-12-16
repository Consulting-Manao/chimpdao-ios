import Foundation
import Testing
@testable import ChimpDAO

/// Grow, étape 4 : les règles de la page d'un pot (G2).
struct PotTextTests {
    private let us = Locale(identifier: "en_US")

    private func pot(
        _ mark: ChimpPotProtocol, value: String?, putIn: Decimal? = nil, state: GrowPot.State = .growing,
        basis: Decimal? = nil, price: Decimal? = nil
    ) -> GrowPot {
        GrowPot(
            mark: mark, drawerID: "main", drawerAddress: "C", asset: mark == .defindex ? .xlm : (mark == .xoxno ? .usdc : .cetes),
            state: state, value: value.flatMap { Decimal(string: $0) }, putIn: putIn, since: nil, basisPriceUSD: basis,
            priceUSD: price, withdrawableNow: nil
        )
    }

    @Test("Tampon : vert pour un pot qui pousse, pas pour des CETES au prix testnet, un pot bloqué ou à renouveler")
    func stamp() {
        #expect(PotText.stamp(pot(.defindex, value: "1"), network: nil).positive)
        #expect(PotText.stamp(pot(.etherfuse, value: "1"), network: .testnet).positive == false)
        #expect(PotText.stamp(pot(.etherfuse, value: "1", state: .frozen), network: .testnet).positive == false)
        #expect(PotText.stamp(pot(.xoxno, value: nil, state: .needsRenewal), network: nil).positive == false)
    }

    @Test("Prix d'un CETES : quatre décimales")
    func price() {
        #expect(PotText.unitPrice(Decimal(string: "0.05471")!, locale: us) == "0.0547 USDC")
    }

    @Test("La fiche « ? » ne parle ni de risques ni des protocoles en dessous (décision de Barth du 2026-10-18)")
    func info() {
        for mark in ChimpPotProtocol.allCases {
            let text = (PotText.info(mark) + " " + PotText.infoHonesty(mark)).lowercased()
            #expect(!text.contains("risk") && !text.contains("blend"))
        }
    }
}
