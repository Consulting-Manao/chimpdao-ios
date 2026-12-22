import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Le compte de frais des histoires testnet : une clé tirée au hasard, ouverte par friendbot une fois par lancement et
/// partagée par toutes les histoires, même lancées ensemble. C'est un vrai compte de frais, signé comme dans l'app ;
/// seule sa clé ne vient pas d'une passkey.
@MainActor
enum TestnetFees {
    private static var opening: Task<FeeAccount, any Error>?

    /// Friendbot, redemandé pendant 60 s au plus (il lui arrive de couper la connexion) ; au-delà, l'histoire échoue en
    /// le disant, et la suivante redemande.
    static func account() async throws -> FeeAccount {
        if let opening, let fee = try? await opening.value { return fee }
        let task = Task {
            let fee = FeeAccount(keyPair: try KeyPair.generateRandomKeyPair(), network: .testnet)
            try await friendbot(fee.address)
            return fee
        }
        opening = task
        return try await task.value
    }

    /// Un compte de frais tel que la chaîne le montre une fois `settled` : le RPC peut lire un ledger en retard sur la
    /// transaction qu'on vient de voir confirmée ; relu 10 s au plus, puis rendu tel quel pour que l'histoire échoue.
    static func state(
        _ client: ChimpDAO.SorobanClient, _ address: String, once settled: (FeeAccountState?) -> Bool
    ) async throws -> FeeAccountState? {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let state = try await client.feeAccountState(address)
            if settled(state) || ContinuousClock.now > deadline { return state }
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// Des XLM de friendbot sur `address`, un compte à ouvrir ou un contrat, et attend de les voir sur la chaîne.
    static func friendbot(_ address: String) async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let request = try #require(config.friendbotRequest(for: address))
        let xlm = try #require(try SACClient.stellarAssets(config: config).first { $0.code == "XLM" }?.contract)
        let deadline = ContinuousClock.now + .seconds(60)
        var lastError: (any Error)?
        while ContinuousClock.now < deadline {
            do { _ = try await URLSession.shared.data(for: request) } catch { lastError = error }
            let arrived = if address.hasPrefix("C") {
                try await SACClient(client: client).balance(token: xlm, holder: address, source: try config.readAccount()) ?? 0 > 0
            } else {
                try await client.feeAccountState(address) != nil
            }
            if arrived { return }
            try await Task.sleep(for: .seconds(3))
        }
        throw StellarError.rpc("friendbot did not fund \(address) within 60 s: \(lastError.map { "\($0)" } ?? "no answer")")
    }
}
