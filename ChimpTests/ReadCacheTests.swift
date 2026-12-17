import Foundation
import Testing
@testable import ChimpDAO

/// Mêmes cas que `read-cache.test.ts` du terminal, avec une horloge factice.
struct ReadCacheTests {
    /// Horloge réglable à la main (`vi.advanceTimersByTime` du terminal).
    private final class Clock {
        var now = ContinuousClock.now
        func advance(_ duration: Duration) { now += duration }
    }

    /// Compte les lectures ; rend les valeurs données, l'une après l'autre (la dernière ensuite).
    private final class Reader {
        private(set) var count = 0
        var values: [String]
        var failure: Error?

        init(_ values: String..., failure: Error? = nil) {
            self.values = values
            self.failure = failure
        }

        func read() async throws -> String {
            count += 1
            if let failure { throw failure }
            return values.count > 1 ? values.removeFirst() : values[0]
        }
    }

    private struct RPCDown: Error {}

    private func cache(_ clock: Clock) -> ReadCache {
        ReadCache(now: { clock.now })
    }

    @Test("Une lecture gardée sert dans la durée sans relire, est relue une fois la durée passée ; une lecture ratée n'est jamais servie")
    func ttlAndFailures() async throws {
        let clock = Clock()
        let cache = cache(clock)
        let reader = Reader("a")
        _ = try await cache.read("k") { try await reader.read() }
        _ = try await cache.read("k") { try await reader.read() }
        #expect(reader.count == 1)
        clock.advance(.seconds(61))
        _ = try await cache.read("k") { try await reader.read() }
        #expect(reader.count == 2)

        let failing = Reader("a", failure: RPCDown())
        let other = self.cache(Clock())
        await #expect(throws: RPCDown.self) { try await other.read("k") { try await failing.read() } }
        await #expect(throws: RPCDown.self) { try await other.read("k") { try await failing.read() } }
        #expect(failing.count == 2)
    }

    @Test("Une écriture vide tout ; juste après, une lecture ne colle pas pendant toute la durée ; après la fenêtre, retour à la durée normale")
    func writeInvalidatesAndSettles() async throws {
        let dropped = cache(Clock())
        let first = Reader("a")
        _ = try await dropped.read("k") { try await first.read() }
        dropped.invalidate()
        _ = try await dropped.read("k") { try await first.read() }
        #expect(first.count == 2)

        let clock = Clock()
        let settling = cache(clock)
        let reader = Reader("before", "after")
        settling.invalidate()
        #expect(try await settling.read("k") { try await reader.read() } == "before")
        clock.advance(.seconds(2))
        #expect(try await settling.read("k") { try await reader.read() } == "after")
        #expect(reader.count == 2)

        let lateClock = Clock()
        let late = cache(lateClock)
        let lateReader = Reader("a")
        late.invalidate()
        lateClock.advance(.seconds(21))
        _ = try await late.read("k") { try await lateReader.read() }
        lateClock.advance(.seconds(2))
        _ = try await late.read("k") { try await lateReader.read() }
        #expect(lateReader.count == 1, "Une lecture faite bien après l'écriture est gardée normalement")
    }

    @Test("Pendant la fenêtre d'après écriture, des lectures identiques simultanées n'en font qu'une")
    func burstCollapsedWhileSettling() async throws {
        let cache = cache(Clock())
        let reader = Reader("a")
        cache.invalidate()
        async let first = cache.read("k") { try await reader.read() }
        async let second = cache.read("k") { try await reader.read() }
        async let third = cache.read("k") { try await reader.read() }
        _ = try await (first, second, third)
        #expect(reader.count == 1)
    }

    @Test("Sans durée (Pocket trouvée) : gardée jusqu'à une écriture ; « Tirer pour rafraîchir » vide sans fenêtre")
    func noTTLAndClear() async throws {
        let clock = Clock()
        let cache = cache(clock)
        let reader = Reader("a")
        _ = try await cache.read("k", ttl: nil) { try await reader.read() }
        clock.advance(.seconds(3_600))
        _ = try await cache.read("k", ttl: nil) { try await reader.read() }
        #expect(reader.count == 1)
        cache.clear()
        _ = try await cache.read("k") { try await reader.read() }
        clock.advance(.seconds(2))
        _ = try await cache.read("k") { try await reader.read() }
        #expect(reader.count == 2, "`clear` n'ouvre pas la fenêtre d'après écriture")
    }
}
