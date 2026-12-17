import Foundation
import Testing
@testable import ChimpDAO

/// Pavé du PIN : les chiffres sont mélangés à chaque ouverture (demande de Barth, 2026-11-10).
struct PinKeypadTests {
    @Test("Pavé mélangé : les dix chiffres, chacun une seule fois, à chaque ouverture")
    func permutation() {
        for _ in 0..<20 {
            #expect(ChimpKeypad.shuffledDigits().sorted() == Array(0...9))
        }
    }
}
