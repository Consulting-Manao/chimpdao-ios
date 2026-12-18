import Foundation
import Testing
@testable import ChimpDAO

/// Revue de sécurité F3, partie 1 : l'expiration d'une autorisation est plafonnée par l'horloge du téléphone.
struct LedgerClockTests {
    /// Repère testnet relevé le 2026-10-16 : ledger 5 223 554 fermé à 09:02:37 UTC (retrait XOXNO de Barth).
    private let anchor = LedgerAnchor(ledger: 5_223_554, time: Date(timeIntervalSince1970: 1_792_141_357))

    private func clock(at seconds: TimeInterval, store: LedgerAnchorStore = MemoryLedgerAnchorStore()) -> LedgerClock {
        let clock = LedgerClock(anchor: anchor, store: store)
        clock.now = { Date(timeIntervalSince1970: 1_792_141_357 + seconds) }
        return clock
    }

    @Test("F3 : un ledger annoncé bien au-delà de ce que l'horloge permet est refusé (autorisation valable des mois) ; le plafond suit le temps, 4 s par ledger au plus plus une marge d'un jour ; le repère testnet de Config est celui relevé sur la chaîne")
    func refusals() {
        // Une heure après le repère, le testnet est vers 5 224 200. Le RPC annonce un million de ledgers de plus (~2 mois).
        #expect(throws: LedgerClockError.self) { try clock(at: 3_600).checked(6_224_200) }

        let day: TimeInterval = 86_400
        #expect(LedgerClock.bound(from: anchor, now: anchor.time.addingTimeInterval(day)) == 5_223_554 + 21_600 + 17_280)
        // Horloge du téléphone en retard sur le repère : jamais en dessous du repère + la marge.
        #expect(LedgerClock.bound(from: anchor, now: anchor.time.addingTimeInterval(-day)) == 5_223_554 + 17_280)
        #expect(ChimpNetworkConfig.testnet.ledgerAnchor == anchor)
    }

    @Test("Un ledger normal est accepté et devient le repère du téléphone ; le plus serré des repères s'applique ; sans aucun repère : accepté et gardé")
    func anchorUpdate() throws {
        let store = MemoryLedgerAnchorStore()
        let clock = clock(at: 3_600, store: store)
        #expect(try clock.checked(5_224_200) == 5_224_200)
        #expect(store.load()?.ledger == 5_224_200)
        // Repère du téléphone 1 h après celui de Config : plafond = 5 224 200 + 0 + 17 280.
        #expect(clock.maximumLedger() == 5_224_200 + LedgerClock.marginLedgers)
        #expect(throws: LedgerClockError.self) { try clock.checked(5_224_200 + LedgerClock.marginLedgers + 1) }
        // Un ledger plus ancien ne recule pas le repère.
        #expect(try clock.checked(5_224_000) == 5_224_000)
        #expect(store.load()?.ledger == 5_224_200)

        let blankStore = MemoryLedgerAnchorStore()
        let blank = LedgerClock(anchor: nil, store: blankStore)
        #expect(try blank.checked(64_140_891) == 64_140_891)
        #expect(blankStore.load()?.ledger == 64_140_891)
    }

    /// Revue de sécurité F-d4e3aeac0b : chaque ledger accepté devenait le repère du téléphone, et la marge d'un jour s'y
    /// ajoutait de nouveau. Quelques réponses d'un RPC menteur repoussaient le plafond de semaines.
    @Test("Un RPC qui annonce chaque fois le plus grand ledger permis ne repousse pas le plafond : seule l'heure écoulée le fait")
    func aLyingRPCCannotPushTheCap() throws {
        // Deux mois après le repère de Config, le téléphone a vu le vrai ledger (un toutes les 5,8 s).
        let twoMonths: TimeInterval = 60 * 86_400
        let store = MemoryLedgerAnchorStore()
        store.save(LedgerAnchor(ledger: 6_117_347, time: anchor.time.addingTimeInterval(twoMonths)))
        let lied = clock(at: twoMonths, store: store)
        for _ in 0..<30 { _ = try lied.checked(try #require(lied.maximumLedger())) }
        #expect(lied.maximumLedger() == 6_117_347 + LedgerClock.marginLedgers)

        // Une heure plus tard : une heure de ledgers de plus, à 4 s chacun, pas davantage.
        let hourLater = anchor.time.addingTimeInterval(twoMonths + 3_600)
        lied.now = { hourLater }
        for _ in 0..<30 { _ = try lied.checked(try #require(lied.maximumLedger())) }
        #expect(lied.maximumLedger() == 6_117_347 + 900 + LedgerClock.marginLedgers)
    }

    /// Le repère du téléphone, daté du futur par une horloge en avance, ne se remplaçait plus une fois l'heure corrigée : le
    /// plafond ne bougeait plus, et un jour plus tard Send, Swap, Grow et les cartes refusaient les vrais ledgers.
    @Test("Horloge du téléphone en avance (douze heures, une semaine), puis corrigée : les vrais ledgers restent acceptés à chaque ouverture pendant un mois, et le plafond suit de nouveau l'heure")
    func aCorrectedClockNeverRefusesRealLedgers() throws {
        let day: TimeInterval = 86_400
        // Mainnet et testnet ferment un ledger toutes les ~5,8 s.
        let real = { (seconds: TimeInterval) in 5_223_554 + UInt32(seconds / 5.8) }
        for ahead in [day / 2, 7 * day] {
            let store = MemoryLedgerAnchorStore()
            _ = try clock(at: day + ahead, store: store).checked(real(day))
            for opening in 1...120 {
                let time = day + Double(opening) * day / 4
                #expect(throws: Never.self, "\(ahead) s ahead, opening \(opening)") { try clock(at: time, store: store).checked(real(time)) }
            }
            #expect(clock(at: 31 * day, store: store).maximumLedger() == real(31 * day) + LedgerClock.marginLedgers)
        }
    }
}
