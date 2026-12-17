import Foundation
import Testing
@testable import ChimpDAO

/// Devise d'affichage (I3) : portage de `netWorthIn`, vecteurs repris de
/// `prices.test.ts`, plus le formatage et le branchement dans le Wallet et les pages de tiroir.
struct DisplayCurrencyTests {
    /// Taux de `prices.test.ts` : XLM 0,20 $, XRP 2 $, USDC 1 $, EUR 0,90 $.
    private let rates: [String: Decimal] = ["XLM": Decimal(string: "0.2")!, "XRP": 2, "USDC": 1, "EUR": Decimal(string: "0.9")!]
    private let holdings = [AssetAmount(code: "XLM", amount: 9900), AssetAmount(code: "XRP", amount: 100)]
    private let enUS = Locale(identifier: "en_US")

    private func money(_ currency: DisplayCurrency, _ prices: [String: Decimal]? = nil) -> DisplayMoney {
        DisplayMoney(currency: currency, usdPrices: prices ?? rates, locale: enUS)
    }

    @Test("netWorthIn : somme exacte (« 2,180 »), conversion par le taux de la devise (2 422,22 € ; 10 900 XLM), fractions exactes, coupé jamais arrondi, XLM en XLM exact")
    func exactValues() {
        #expect(money(.usd).value(holdings) == 2180)
        #expect(money(.eur).value(holdings) == Decimal(string: "2422.22")!)
        #expect(money(.xlm).value(holdings) == 10900)
        // 0,1 + 0,2 XLM à 0,20 $ = 0,06 $, sans poussière de flottant.
        let value = money(.usd).value([AssetAmount(code: "XLM", amount: Decimal(string: "0.1")!), AssetAmount(code: "XLM", amount: Decimal(string: "0.2")!)])
        #expect(value == Decimal(string: "0.06")!)
        // Coupé, jamais arrondi : 1,999 $ reste 1,99 $ ; le yen n'a pas de décimales (243 210,9 → 243 210).
        #expect(money(.usd).value([AssetAmount(code: "USDC", amount: Decimal(string: "1.999")!)]) == Decimal(string: "1.99")!)
        let jpy = money(.jpy, ["USDC": 1, "JPY": Decimal(string: "0.01")!])
        #expect(jpy.value([AssetAmount(code: "USDC", amount: Decimal(string: "2432.109")!)]) == 243210)
        // XLM affiché en XLM : exactement le solde (prix réel de l'oracle), pas 6 999,99 pour 7 000.
        let xlm = money(.xlm, ["XLM": Decimal(string: "0.22199559495484")!, "USDC": 1])
        #expect(xlm.value([AssetAmount(code: "XLM", amount: 7000)]) == 7000)
        #expect(xlm.value([AssetAmount(code: "XLM", amount: Decimal(string: "1234.5678901")!)]) == Decimal(string: "1234.56")!)
        #expect(xlm.value([AssetAmount(code: "XLM", amount: 3000), AssetAmount(code: "XLM", amount: 7000)]) == 10000)
    }

    @Test("netWorthIn : un avoir sans prix ou une devise sans prix refuse le total, jamais de total partiel ; un solde nul n'a pas besoin de prix")
    func refusals() {
        #expect(money(.usd).value([AssetAmount(code: "BLND", amount: 5)]) == nil)
        // Vecteur du terminal : CHF sans taux. CHF n'est plus proposé (non coté par Reflector) : même règle avec le yen.
        #expect(money(.jpy).value([AssetAmount(code: "USDC", amount: 1)]) == nil)
        #expect(money(.jpy).rate == nil)
        #expect(money(.eur, ["USDC": 1, "EUR": 0]).rate == nil, "Un prix nul ne sert jamais de diviseur")
        #expect(money(.usd).value([AssetAmount(code: "BLND", amount: 0), AssetAmount(code: "USDC", amount: 5)]) == 5)
        #expect(money(.eur).value([]) == 0)
    }

    @Test("Prix demandés à l'oracle : les actifs détenus, plus la devise (sauf le dollar)")
    func priceCodes() {
        #expect(DisplayMoney.priceCodes(held: ["XLM", "USDC"], currency: .usd) == ["XLM", "USDC"])
        #expect(DisplayMoney.priceCodes(held: ["USDC"], currency: .eur) == ["USDC", "EUR"])
        #expect(DisplayMoney.priceCodes(held: ["XLM"], currency: .xlm) == ["XLM"])
    }

    @Test("Texte : symbole court, décimales de la devise, XLM à la suite du nombre")
    func text() {
        #expect(money(.usd).text(2180) == "$2,180.00")
        #expect(money(.eur).text(Decimal(string: "2422.22")!) == "€2,422.22")
        #expect(money(.gbp).text(Decimal(string: "12.5")!) == "£12.50")
        #expect(money(.jpy).text(243210) == "¥243,210")
        #expect(money(.xlm).text(10900) == "10,900 XLM")
        #expect(money(.xlm).text(Decimal(string: "6758.92")!) == "6,758.92 XLM")
        #expect(money(.usd).text(620, style: .wholeWhenRound) == "$620")
        #expect(money(.usd).text(Decimal(string: "62.5")!, style: .wholeWhenRound) == "$62.50")
        #expect(money(.usd).text(Decimal(string: "0.07")!, style: .wholeWhenRound) == "$0.07")
        #expect(money(.usd).text(Decimal(string: "6.2")!, style: .signed) == "+$6.20")
        #expect(money(.usd).text(1200, style: .upToDigits) == "$1,200")
    }

    // MARK: Réglage

    @Test("Réglage : dollar par défaut, enregistré, relu, remis à zéro par « Erase everything »")
    func preference() throws {
        let store = InMemoryPreferencesStore()
        let preferences = AppPreferences(store: store)
        #expect(preferences.currency == .usd)
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet, preferences: preferences)
        let model = SettingsModel(session: session, walletCards: [])
        model.isChoosingCurrency = true
        model.choose(.gbp)
        #expect(!model.isChoosingCurrency)
        #expect(store.values[.currency] == "gbp")
        #expect(AppPreferences(store: store).currency == .gbp)
        #expect(AppPreferences(store: InMemoryPreferencesStore([.currency: "btc"])).currency == .usd)
        #expect(AppPreferences(store: InMemoryPreferencesStore([.currency: "chf"])).currency == .usd, "Ancien choix CHF : dollar")
        try session.eraseEverything()
        #expect(preferences.currency == .usd && store.values.isEmpty)
    }

    // MARK: Wallet et tiroirs

    private func snapshot(_ currency: DisplayCurrency, prices: [String: Decimal]) -> WalletSnapshot {
        WalletSnapshot(
            currency: currency,
            main: DrawerBalance(assets: [AssetAmount(code: "USDC", amount: 900), AssetAmount(code: "XLM", amount: 0)]),
            cards: [CardBalance(id: "k1", number: "0007", name: "Banana", color: .banana, assets: [AssetAmount(code: "XLM", amount: 1000)])],
            weeklyChange: nil, usdPrices: prices, fetchedAt: .distantPast
        )
    }

    @Test("Wallet en euros : total et tiroirs convertis, sans taux de l'euro montants par actif ; page d'un tiroir en XLM")
    func walletAndDrawerInTheChosenCurrency() {
        let euro = WalletViewModel.format(snapshot(.eur, prices: ["USDC": 1, "XLM": Decimal(string: "0.2")!, "EUR": Decimal(string: "0.9")!]))
        let expected = DisplayMoney(currency: .eur, usdPrices: [:])
        #expect(euro.total == expected.text(Decimal(string: "1222.22")!), "1 100 $ / 0,9")
        #expect(euro.mainAmount == expected.text(1000))
        #expect(euro.cards[0].amount == expected.text(Decimal(string: "222.22")!))
        #expect(!euro.isShowingAssetAmounts)

        let noRate = WalletViewModel.format(snapshot(.eur, prices: ["USDC": 1, "XLM": Decimal(string: "0.2")!]))
        #expect(noRate.isShowingAssetAmounts)
        #expect(noRate.total == WalletViewModel.assetText(snapshot(.eur, prices: [:]).allAssets))

        let inXLM = snapshot(.xlm, prices: ["USDC": 1, "XLM": Decimal(string: "0.2")!])
        let content = DrawerDetailModel.content(inXLM.main, snapshot: inXLM, signers: [], address: nil)
        let xlm = DisplayMoney(currency: .xlm, usdPrices: [:])
        #expect(content.total == xlm.text(4500), "900 USDC / 0,20 $")
        #expect(content.assets.map(\.value) == [xlm.text(4500, style: .wholeWhenRound)])
    }
}
