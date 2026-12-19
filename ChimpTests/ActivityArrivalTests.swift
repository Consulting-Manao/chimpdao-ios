import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 6, étape 1 : une arrivée d'USDC par Circle CCTP dans l'Activity (« ARRIVED », « from Ethereum · via
/// Circle CCTP », décision de Barth du 2026-10-15). Vecteur : le premier vrai transfert Sepolia → Stellar de
/// `CCTPMessageTests` (2 USDC vers `GBCQ…V5KK`).
struct ActivityArrivalTests {
    private let cctp = IntegrationConfig.testnet.cctp!
    private let drawer = "GBCQATHVGEMQWIP3HANAMXICFDZRABAIJTGKLLJ2FX4L7VH6AXVDV5KK"

    private func transfer(from: String, to: String, amount: Decimal = 2) -> ActivityRecord {
        ActivityRecord(id: "stellar:h:1", event: .transfer, hash: CCTPMessageTests.vectors[0].stellarTx, from: from, to: to,
                       assetCode: "USDC", amount: amount, at: Date(timeIntervalSince1970: 1_791_000_000), isLocal: false, ledger: 5_100_000)
    }

    /// Les lignes telles que l'historique les garde, derrière un nœud pour qui leur transaction a réussi et appelle
    /// `function` de `contract` avec ce message (`nil` : un nœud qui ne la connaît plus).
    private func detailed(_ rows: [ActivityRecord], message: Data?, contract: String? = nil, function: String = "mint_and_forward") async throws -> ActivityRecord {
        let envelope = try message.map {
            try ChimpDAO.SorobanClient(config: .testnet).contractCall(
                source: try Account(accountId: ChimpNetworkConfig.testnet.legacyDeployer, sequenceNumber: 1),
                contract: contract ?? cctp.forwarder, function: function, arguments: [.bytes($0), .bytes(Data(count: 65))]
            ).encodedEnvelope()
        }
        let node = ScriptedRPC.client { _, _ in
            ["latestLedger": 2, "latestLedgerCloseTime": "2", "oldestLedger": 1]
                .merging(envelope.map { ["status": "SUCCESS", "envelopeXdr": $0] } ?? ["status": "NOT_FOUND"]) { $1 }
        }
        return try #require(await ChainActivityHistory(source: node, assets: [], cctp: cctp).detailingArrivals(rows).first)
    }

    @Test("Un transfert venu du CctpForwarder vers un tiroir est une arrivée ; d'ailleurs, un paiement reçu comme avant")
    func classification() {
        let rows = ActivityRecord.classifyingArrivals(
            [transfer(from: cctp.forwarder, to: drawer), transfer(from: "GDZE7UWGO3PS6R6RI6F3XIJLX7WGIEFD3X4YQO4AJH4LS3KDY6LLFXG2", to: drawer)],
            forwarder: cctp.forwarder, drawers: [drawer]
        )
        #expect(rows[0].event == .bridgeArrival)
        #expect(rows[0].kind(drawers: [drawer]) == .arrived)
        #expect(rows[0].protocolName == "Circle CCTP")
        #expect(rows[1].event == .transfer)
        #expect(rows[1].kind(drawers: [drawer]) == .received)
    }

    @Test("Détails lus dans le vrai message : Ethereum, 0x2226…d55c, frais 0 ; un message qui ne désigne pas ce tiroir, ou passé à un autre contrat que celui de Circle : aucun détail")
    func details() async throws {
        let message = try #require(Data(hex: CCTPMessageTests.vectors[0].message))
        let arrival = ActivityRecord.classifyingArrivals([transfer(from: cctp.forwarder, to: drawer)], forwarder: cctp.forwarder, drawers: [drawer])
        let read = try await detailed(arrival, message: message)
        #expect(read.sourceChain == "Ethereum")
        #expect(read.sourceAddress == "0x222650f98a19d45b1275842786d4319f5d39d55c")
        #expect(read.bridgeFee == 0)
        // Autre tiroir, autre montant, transaction illisible : la ligne reste une arrivée, sans détails inventés.
        let elsewhere = ActivityRecord.classifyingArrivals(
            [transfer(from: cctp.forwarder, to: Fixture.account)],
            forwarder: cctp.forwarder, drawers: [Fixture.account]
        )
        #expect(try await detailed(elsewhere, message: message).sourceChain == nil)
        let wrongAmount = ActivityRecord.classifyingArrivals([transfer(from: cctp.forwarder, to: drawer, amount: 3)], forwarder: cctp.forwarder, drawers: [drawer])
        #expect(try await detailed(wrongAmount, message: message).sourceChain == nil)
        let plain = try await detailed(arrival, message: nil)
        #expect(plain.event == .bridgeArrival && plain.sourceChain == nil)
        // Le contrat d'un inconnu, qui appellerait ensuite celui de Circle, reçoit le message qu'il veut : il choisirait
        // l'adresse affichée à côté de « Copy ». Une autre fonction du contrat de Circle ne dit rien non plus.
        #expect(try await detailed(arrival, message: message, contract: Fixture.account).sourceAddress == nil)
        #expect(try await detailed(arrival, message: message, function: "forward").sourceAddress == nil)
    }

    @Test("Ligne « Arrived in … », « from Ethereum · via Circle CCTP », tampon ARRIVED ; ni « Send back » ni « Pay again »")
    func row() throws {
        var arrival = try #require(ActivityRecord.classifyingArrivals([transfer(from: cctp.forwarder, to: drawer)], forwarder: cctp.forwarder, drawers: [drawer]).first)
        arrival.sourceChain = "Ethereum"
        let row = try #require(ActivityViewModel.row(for: arrival, drawers: [.main(drawer)], addresses: [drawer], cardName: { _ in nil }))
        #expect(row.stamp == .arrived)
        #expect(row.meta.hasSuffix("from Ethereum · via Circle CCTP"))
        #expect(row.tone == .positive)
        #expect(ActivityViewModel.prefill(for: arrival, kind: .arrived) == nil)
        arrival.sourceChain = nil
        #expect(ActivityViewModel.arrivalLine(arrival) == "from another chain · via Circle CCTP")
        let net = try #require(ActivityViewModel.net(of: [arrival], filter: .all, addresses: [drawer]))
        #expect(net.tone == .positive)
    }

    // MARK: ROZO (2026-10-16)

    private let rozo = IntegrationConfig.testnet.rozo!

    @Test("Un transfert venu d'un payeur de ROZO vers un tiroir : « ARRIVED · from Base · via ROZO » ; vers un autre compte, rien")
    func rozoArrival() throws {
        let sources = ActivityRecord.arrivalSources(cctp: cctp, rozo: rozo)
        #expect(sources[cctp.forwarder]?.protocolName == "Circle CCTP")
        let payer = try #require(rozo.payoutAccounts.first)
        let rows = ActivityRecord.classifyingArrivals(
            [transfer(from: payer, to: drawer, amount: Decimal(string: "0.1")!), transfer(from: payer, to: Fixture.account),
             transfer(from: payer, to: drawer, amount: Decimal(string: "0.01")!)],
            sources: sources, drawers: [drawer]
        )
        #expect(rows[0].event == .bridgeArrival)
        #expect(rows[0].protocolName == "ROZO")
        #expect(rows[0].sourceChain == "Base")
        #expect(rows[0].kind(drawers: [drawer]) == .arrived)
        #expect(rows[1].event == .transfer)
        #expect(ActivityViewModel.arrivalLine(rows[0]) == "from Base · via ROZO")
        #expect(rows[2].kind(drawers: [drawer]) == .dust, "N'importe qui fait livrer presque rien chez un autre")
    }
}
