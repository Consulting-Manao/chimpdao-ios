import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Le compte de frais des histoires testnet : une clé tirée au hasard, ouverte par friendbot une fois par lancement.
/// C'est un vrai compte de frais, signé comme dans l'app ; seule sa clé ne vient pas d'une passkey.
@MainActor
enum TestnetFees {
    private static let fee = FeeAccount(keyPair: try! KeyPair.generateRandomKeyPair(), network: .testnet)
    private static var opened = false

    /// Friendbot, redemandé pendant 60 s au plus (il lui arrive de couper la connexion) ; au-delà, l'histoire échoue en
    /// le disant.
    static func account() async throws -> FeeAccount {
        guard !opened else { return fee }
        try await friendbot(fee.address)
        opened = true
        return fee
    }

    /// Ouvre `address` par friendbot, et attend de le voir sur la chaîne.
    static func friendbot(_ address: String) async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let request = try #require(config.friendbotRequest(for: address))
        let deadline = ContinuousClock.now + .seconds(60)
        var lastError: (any Error)?
        while ContinuousClock.now < deadline {
            do { _ = try await URLSession.shared.data(for: request) } catch { lastError = error }
            if try await client.feeAccountState(address) != nil { return }
            try await Task.sleep(for: .seconds(3))
        }
        throw StellarError.rpc("friendbot did not fund \(address) within 60 s: \(lastError.map { "\($0)" } ?? "no answer")")
    }
}
