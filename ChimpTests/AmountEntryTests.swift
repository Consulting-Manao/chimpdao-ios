import Foundation
import Testing
@testable import ChimpDAO

/// Saisie d'un montant au pavé (C2) : la valeur envoyée ne dépend jamais de la langue du téléphone.
struct AmountEntryTests {
    private let french = Locale(identifier: "fr_FR")
    private let english = Locale(identifier: "en_US")

    /// Tape une suite de touches ; `"."` = touche décimale (« , » ou « . » selon la langue, peu importe ici).
    private func typed(_ keys: String, maxFractionDigits: Int = 7) -> AmountEntry {
        var entry = AmountEntry()
        for character in keys {
            if character == "." {
                entry.apply(.decimal, maxFractionDigits: maxFractionDigits)
            } else if let digit = character.wholeNumberValue {
                entry.apply(.digit(digit), maxFractionDigits: maxFractionDigits)
            }
        }
        return entry
    }

    @Test("La valeur ne dépend jamais de la langue : « 25,5 » en français vaut 25.5, le séparateur de milliers n'est qu'à l'affichage")
    func languageNeverChangesTheValue() {
        let entry = typed("25.5")
        #expect(entry.displayText(locale: french) == "25,5")
        #expect(entry.displayText(locale: english) == "25.5")
        #expect(entry.value == Decimal(255) / 10)
        #expect(entry.canonicalText == "25.5")

        let thousands = typed("4001")
        #expect(thousands.displayText(locale: english) == "4,001")
        let frenchText = thousands.displayText(locale: french)
        #expect(frenchText.filter(\.isNumber) == "4001")
        #expect(!frenchText.contains(","))
        #expect(thousands.value == 4001)
        #expect(thousands.canonicalText == "4001")
    }

    @Test("Limites du pavé : décimales par actif, une seule touche décimale, 12 chiffres au plus (décimales comprises)")
    func keypadLimits() {
        // (touches tapées, décimales max, touche en plus, texte attendu après la touche refusée)
        let rows: [(keys: String, maxFraction: Int, extra: ChimpKeypadKey, text: String)] = [
            ("1.23", SendAsset.usdc.maxFractionDigits, .digit(4), "1.23"),
            ("1.1234567", SendAsset.xlm.maxFractionDigits, .digit(8), "1.1234567"),
            ("5", 0, .decimal, "5"),
            ("1.5", 7, .decimal, "1.5"),
            ("123456789012", 7, .digit(3), "123456789012"),
            ("1234567890.12", 7, .digit(3), "1234567890.12"),
        ]
        for row in rows {
            var entry = typed(row.keys, maxFractionDigits: row.maxFraction)
            #expect(entry.canonicalText == row.text, "\(row.keys)")
            #expect(entry.apply(row.extra, maxFractionDigits: row.maxFraction) == false, "\(row.keys)")
            #expect(entry.canonicalText == row.text, "\(row.keys)")
        }
    }

    @Test("Édition : pas de zéro inutile en tête, « 0, » si le séparateur vient en premier, effacer retire décimale, séparateur, puis partie entière")
    func editing() {
        var zero = typed("0")
        #expect(zero.apply(.digit(0), maxFractionDigits: 7) == false)
        zero.apply(.digit(7), maxFractionDigits: 7)
        #expect(zero.canonicalText == "7")

        let decimalFirst = typed(".")
        #expect(decimalFirst.displayText(locale: french) == "0,")
        #expect(decimalFirst.value == 0)
        #expect(!decimalFirst.isEmpty)

        var entry = typed("12.3")
        entry.apply(.delete, maxFractionDigits: 7)
        #expect(entry.displayText(locale: english) == "12.")
        entry.apply(.delete, maxFractionDigits: 7)
        #expect(entry.displayText(locale: english) == "12")
        entry.apply(.delete, maxFractionDigits: 7)
        entry.apply(.delete, maxFractionDigits: 7)
        #expect(entry.isEmpty)
        #expect(entry.apply(.delete, maxFractionDigits: 7) == false)
        #expect(entry.displayText(locale: english) == "0")
    }

    @Test("Changement d'actif et « Max » : décimales en trop coupées, solde tronqué jamais arrondi, « 62,50 » affiché pour 62.5 envoyé")
    func clampingAndMax() {
        let entry = typed("1.2345678")
        #expect(entry.clamped(toFractionDigits: 2).canonicalText == "1.23")
        #expect(entry.clamped(toFractionDigits: 0).canonicalText == "1")
        #expect(entry.clamped(toFractionDigits: 7).canonicalText == "1.2345678")

        let balance = Decimal(string: "1.239", locale: Locale(identifier: "en_US_POSIX"))!
        let fromBalance = AmountEntry(balance, maxFractionDigits: 2)
        #expect(fromBalance.canonicalText == "1.23")
        #expect(fromBalance.value <= balance)

        let max = AmountEntry(Decimal(string: "62.5", locale: Locale(identifier: "en_US_POSIX"))!, maxFractionDigits: 2, minFractionDigits: 2)
        #expect(max.displayText(locale: french) == "62,50")
        #expect(max.value == Decimal(625) / 10)
        #expect(AmountEntry(720, maxFractionDigits: 2, minFractionDigits: 2).canonicalText == "720")
    }

    @Test("Soldes affichés : tronqués vers le bas jamais arrondis, 2 décimales au plus, « < 0.01 » pour un solde minuscule, valeur exacte disponible")
    func displayedBalances() {
        let posix = Locale(identifier: "en_US_POSIX")
        let value = { (text: String) in Decimal(string: text, locale: posix)! }
        #expect(value("6.375").truncated(to: 2) == Decimal(637) / 100)
        #expect(Decimal(720).isWhole)
        #expect(!value("6.375").isWhole)
        // Capture de Barth : « 999,6196784 » illisible.
        #expect(SendAsset.xlm.displayed(value("999.6196784"), locale: french) == "999,61")
        #expect(SendAsset.xlm.displayedWithCode(value("994.6196784"), locale: english) == "994.61 XLM")
        // Jamais arrondi au-dessus.
        #expect(SendAsset.xlm.displayed(value("0.0199999"), locale: english) == "0.01")
        #expect(SendAsset.xlm.displayed(value("1999.9999999"), locale: english) == "1,999.99")
        // Décimales utiles seulement pour XLM, 0 ou 2 pour USDC.
        #expect(SendAsset.xlm.displayed(value("1250.5"), locale: english) == "1,250.5")
        #expect(SendAsset.xlm.displayed(1000, locale: english) == "1,000")
        #expect(SendAsset.usdc.displayed(720, locale: english) == "720")
        #expect(SendAsset.usdc.displayed(value("62.5"), locale: english) == "62.50")
        #expect(SendAsset.usdc.displayed(value("62.509"), locale: english) == "62.50")
        // Non nul mais sous 0,01 : jamais « 0 ».
        #expect(SendAsset.xlm.displayedWithCode(value("0.0000001"), locale: french) == "< 0,01 XLM")
        #expect(SendAsset.usdc.displayed(value("0.009"), locale: english) == "< 0.01")
        #expect(SendAsset.xlm.displayed(0, locale: english) == "0")
        // Actif hors liste : même règle.
        #expect(SendAsset.displayed(value("3.14159"), code: "EURC", locale: english) == "3.14")
        // La valeur exacte reste disponible (Max, montant signé, reçus).
        #expect(SendAsset.xlm.formatted(value("999.6196784"), locale: english) == "999.6196784")
        #expect(SendAsset.xlm.formatted(value("1250.5"), locale: english) == "1,250.5")
        #expect(SendAsset.usdc.formatted(value("62.5"), locale: english) == "62.50")
        #expect(SendAsset.usdc.formattedWithCode(value("62.5"), locale: french) == "62,50 USDC")
    }
}
