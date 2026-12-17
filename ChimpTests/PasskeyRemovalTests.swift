import Foundation
import Testing
import stellarsdk
@testable import ChimpDAO

/// Retirer la passkey d'un Main quand Stellar ne répond pas : une lecture ratée cachait l'avertissement « this passkey
/// unlocks your fee account ». Rien n'est retiré tant que le compte de frais n'a pas été lu.
@MainActor
struct PasskeyRemovalTests {
    /// La chaîne du simulateur, sauf la liste des passkeys du Main, illisible.
    private struct PasskeysUnreadable: PasskeyChangeService {
        let chain = MockPasskeyChangeService()

        func passkeys(of account: String) async throws -> [PasskeySigner] { throw URLError(.notConnectedToInternet) }
        func prepare(account: String, change: CardMembershipClient.PasskeyChange) async throws -> CardMembershipClient.PreparedPasskeyChange {
            try await chain.prepare(account: account, change: change)
        }
        func needsRefresh(_ prepared: CardMembershipClient.PreparedPasskeyChange) async throws -> Bool { false }
        func submit(_ prepared: CardMembershipClient.PreparedPasskeyChange, signed: Approval) async throws -> String {
            try await chain.submit(prepared, signed: signed)
        }
        func unfundedFeeAccount(of account: String) async throws -> String? { nil }
        func waitForFunds(_ address: String) async throws {}
        func runsPasskeyCode(_ account: String) async throws -> Bool { true }
    }

    @Test func anUnreadableFeeAccountRemovesNothing() async throws {
        let config = ChimpNetworkConfig.testnet
        let account = try ChimpAccountClient.predictedAddress(
            deployer: config.legacyDeployer, salt: SorobanAuth.randomBytes(count: 32), network: .testnet
        )
        try FeeKeyVault.shared.save(seed: Data(repeating: 0x09, count: 32), credential: Data(), for: account)
        defer { FeeKeyVault.shared.forget(account) }
        let model = PasskeyChangeModel(
            mode: .remove(publicKey: PasskeyCoreTests.key), account: account,
            session: AppSession(store: InMemoryLocalWalletStore(), config: config), signer: MockChipSigner(),
            authenticator: MockPasskeyAuthenticator(), service: PasskeysUnreadable()
        )
        await model.checkFeeAtRisk()
        guard case .network = model.problem else { Issue.record("the failed read is not said: \(String(describing: model.problem))"); return }
        await model.start()
        guard case .network = model.problem else { Issue.record("removal went on: \(String(describing: model.problem))"); return }
        #expect(!model.isShowingPINSheet && !model.isShowingTapSheet && !model.isChoosingApprover)
    }
}
