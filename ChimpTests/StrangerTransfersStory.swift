import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Ce que n'importe qui peut faire entrer dans l'historique d'un autre, sur testnet, sans rien lui demander :
/// - `transfer_from(…, 0)` du SAC d'XLM : la chaîne publie un `transfer` **depuis** le tiroir de la victime, vers l'adresse
///   que l'inconnu choisit (taillée pour ressembler à celle d'un contact) ;
/// - un versement de presque rien.
///
/// L'Activity ne montre pas le premier (« You paid… » serait faux, « Pay again » paierait l'inconnu) et replie le second.
/// Lancer avec `TEST_RUNNER_CHIMP_TESTNET=1`.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CHIMP_TESTNET"] == "1"))
struct StrangerTransfersStory {
    @Test("Un inconnu publie un transfert de 0 au nom de la victime, puis lui verse 1 stroop : l'Activity ne montre aucun paiement, et replie le stroop", .timeLimit(.minutes(3)))
    func aStrangerWritesNoPaymentInSomeoneElsesHistory() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = ChimpDAO.SorobanClient(config: config)
        let victim = try SorobanAuth.randomBytes(count: 32).encodeContractId()
        let stranger = FeeAccount(keyPair: try KeyPair.generateRandomKeyPair(), network: .testnet)
        try await TestnetFees.friendbot(stranger.address)
        let before = try await client.latestLedger()

        let source = try await client.source(paidBy: stranger)
        func publish(_ function: String, _ arguments: [SCValXDR]) async throws -> String {
            let call = try client.contractCall(source: source, contract: Fixture.xlmSAC, function: function, arguments: arguments)
            return try await client.prepareAndSubmit(call, fee: stranger)
        }
        let forged = try await publish("transfer_from", [.address(try SACClient.address(stranger.address))]
            + SACClient.transferArguments(from: victim, to: stranger.address, units: 0))
        let dust = try await publish("transfer", SACClient.transferArguments(from: stranger.address, to: victim, units: 1))

        // Seulement les ledgers d'après `before` ; le RPC peut avoir un ledger de retard sur la transaction confirmée.
        let history = ChainActivityHistory(source: client, assets: try SACClient.stellarAssets(config: config))
        var activity = AccountActivity(coverage: ActivityCoverage(addresses: [victim], fromLedger: 1, toLedger: before))
        let deadline = ContinuousClock.now + .seconds(15)
        while !activity.records.contains(where: { $0.hash == dust }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(1))
            activity = try await history.sync(account: victim, drawers: [], activity: activity) { _ in }
        }

        let published = try await client.contractEvents(
            filters: try #require(ChainActivityHistory.filterGroups(drawers: [victim]).first), startLedger: before,
            endLedger: try #require(activity.coverage).toLedger
        )
        let transfers = published.events.filter { $0.topics.first == ChainActivityHistory.transferTopic }
        #expect(transfers.map(\.transactionHash) == [forged, dust], "La chaîne publie bien les deux")
        let tickets = ActivityViewModel.tickets(
            for: activity.records, filter: .all, drawers: [.main(victim)], cardName: { _ in nil }, calendar: .current, now: .now
        )
        #expect(tickets.flatMap(\.rows).map(\.title).isEmpty)
        #expect(tickets.flatMap(\.dust).map(\.record?.hash) == [dust])
    }
}
