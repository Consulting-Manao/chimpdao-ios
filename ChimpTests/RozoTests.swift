import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 6 (suite) : ROZO, intermédiaire de confiance (décision de Barth du 2026-10-16). Vecteurs : de vraies
/// réponses de l'API testnet relevées le 2026-10-16 (devis à blanc et commande non payée vers le Main de la carte n°7).
struct RozoTests {
    private let config = IntegrationConfig.testnet.rozo!
    private let main = "CASBWZTE3GU4VVBC2Q3V6VXCHTG7VLHG45AJXEJ64IVNQSDLEDRBD3RP"

    /// `POST /payments` (commande de 0,01 USDC, jamais payée) : montants en nombres.
    static let createdOrder = #"""
    {"id":"pay_7xGFFCtr1koYAmkGp1DNu9DL","appId":"rozoDemo","orderId":"chimpdao-probe-1792135192","status":"payment_unpaid","type":"exactIn","createdAt":"2026-10-16T07:19:55.079139+00:00","updatedAt":"2026-10-16T07:19:55.079139+00:00","expiresAt":"2026-10-16T07:29:54.93+00:00","display":{"title":"ChimpDAO probe (unpaid)","currency":"USD"},"source":{"chainId":"84532","tokenSymbol":"USDC","tokenAddress":"0x036cbd53842c5426634e7929541ec2318f3dcf7e","amount":0.01,"receiverAddress":"0x4843B70de3Aa77CFbfDA0BAf468e3C4f32B1FA34","fee":0},"destination":{"chainId":"1500","receiverAddress":"CASBWZTE3GU4VVBC2Q3V6VXCHTG7VLHG45AJXEJ64IVNQSDLEDRBD3RP","tokenSymbol":"USDC","tokenAddress":"USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5","amount":0.01}}
    """#

    /// `POST /payments?dryrun=true` (0,10 USDC) : montants en texte.
    static let dryRun = #"""
    {"fee":"0","type":"exactIn","source":{"chainId":"84532","tokenSymbol":"USDC","tokenAddress":"0x036cbd53842c5426634e7929541ec2318f3dcf7e","amount":"0.10","fee":"0"},"destination":{"chainId":"1500","receiverAddress":"CASBWZTE3GU4VVBC2Q3V6VXCHTG7VLHG45AJXEJ64IVNQSDLEDRBD3RP","tokenSymbol":"USDC","tokenAddress":"USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5","amount":"0.10"}}
    """#

    private func response(_ status: Int, _ body: String) -> RozoClient.HTTPTransport {
        { request in
            (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    // MARK: Lecture

    @Test("Lectures de l'API : une vraie commande (identifiant, état, expiration, montants en nombres, adresse de dépôt), les états de la documentation et « payment_payout_started » vu au premier test réel, les dates, le devis à blanc (montants en texte)")
    func reading() async throws {
        // Une vraie commande se lit : identifiant, état, expiration, montants en nombres, adresse de dépôt
        do {
            let order = try RozoClient.order(from: Data(Self.createdOrder.utf8))
            #expect(order.id == "pay_7xGFFCtr1koYAmkGp1DNu9DL")
            #expect(order.status == .unpaid)
            #expect(order.sourceAmount == Decimal(string: "0.01"))
            #expect(order.destinationAmount == Decimal(string: "0.01"))
            #expect(order.depositAddress == "0x4843B70de3Aa77CFbfDA0BAf468e3C4f32B1FA34")
            #expect(order.destinationAddress == main)
            let expires = try #require(order.expiresAt)
            #expect(abs(expires.timeIntervalSince1970 - 1_792_135_794.93) < 0.001)
            #expect(order.problems(recipient: main, requested: Decimal(string: "0.01")!, config: config).isEmpty)
        }
        // États lus : ceux de la documentation, et « payment_payout_started » vu au premier test réel
        do {
            #expect(RozoOrder.Status("payment_unpaid") == .unpaid)
            #expect(RozoOrder.Status("payment_payin_completed") == .payinCompleted)
            #expect(RozoOrder.Status("payment_payout_started") == .payoutStarted)
            #expect(RozoOrder.Status("payment_completed") == .completed)
            #expect(RozoOrder.Status("payment_bounced").isFinal)
            #expect(!RozoOrder.Status("payment_payout_started").isFinal)
            #expect(RozoOrder.Status("payment_refunded") == .other("payment_refunded"))
        }
        // Dates : fractions de seconde de 2 ou 6 chiffres, ou aucune
        do {
            let short = try #require(RozoClient.date("2026-10-16T07:29:54.93+00:00"))
            let long = try #require(RozoClient.date("2026-10-16T07:19:55.079139+00:00"))
            let none = try #require(RozoClient.date("2026-10-16T07:29:54+00:00"))
            #expect(abs(short.timeIntervalSince(none) - 0.93) < 0.001)
            #expect(abs(long.timeIntervalSince1970 - 1_792_135_195.079139) < 0.001)
            #expect(RozoClient.date("hier") == nil)
        }
        // Le devis à blanc se lit (montants en texte)
        do {
            let client = RozoClient(config: config)
            client.transport = response(200, Self.dryRun)
            let quote = try await client.quote(amount: Decimal(string: "0.1")!, recipient: main)
            #expect(quote == RozoQuote(sourceAmount: Decimal(string: "0.10")!, destinationAmount: Decimal(string: "0.10")!, fee: 0))
        }
    }

    @Test("Requêtes : corps d'une commande (démo testnet, exactIn, Base Sepolia → Stellar, USDC, destinataire en clair) ; refus de l'API nommés (adresse, montant trop haut), le reste garde son code")
    func requests() async throws {
        // Corps d'une commande : démo testnet, exactIn, Base Sepolia → Stellar, USDC, destinataire en clair
        do {
            let client = RozoClient(config: config)
            client.orderReference = { "chimpdao-test" }
            let body = client.body(amount: Decimal(string: "0.1")!, recipient: main)
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            #expect(String(decoding: data, as: UTF8.self) == #"{"appId":"rozoDemo","destination":{"chainId":"1500","receiverAddress":"CASBWZTE3GU4VVBC2Q3V6VXCHTG7VLHG45AJXEJ64IVNQSDLEDRBD3RP","tokenSymbol":"USDC"},"display":{"currency":"USD","title":"ChimpDAO"},"orderId":"chimpdao-test","source":{"amount":"0.10","chainId":"84532","tokenSymbol":"USDC"},"type":"exactIn"}"#)
        }
        // Refus de l'API nommés : adresse, montant trop haut ou trop bas ; le reste garde son code
        do {
            let client = RozoClient(config: config)
            client.transport = response(400, #"{"error":{"code":"invalidAddress","message":"destination.receiverAddress invalid for chain"},"requestId":"x"}"#)
            await #expect(throws: RozoError.invalidAddress) { try await client.quote(amount: 1, recipient: main) }
            client.transport = response(400, #"{"error":{"code":"amountTooHigh","message":"amount must be ≤ 1"}}"#)
            await #expect(throws: RozoError.amountTooHigh) { try await client.quote(amount: 2, recipient: main) }
            client.transport = response(400, #"{"error":{"code":"display required","message":"x"}}"#)
            await #expect(throws: RozoError.http(400, "display required: x")) { try await client.quote(amount: 1, recipient: main) }
        }
    }

    // MARK: Contrôle de la commande

    @Test("Une commande qui ne correspond pas à la demande est refusée champ par champ, et createOrder ne montre rien d'une commande vers un autre destinataire")
    func orderControl() async throws {
        // Une commande qui ne correspond pas à la demande est refusée, champ par champ
        do {
            let good = try RozoClient.order(from: Data(Self.createdOrder.utf8))
            func with(_ change: (inout [String: Any]) -> Void) throws -> RozoOrder {
                var object = try #require(try JSONSerialization.jsonObject(with: Data(Self.createdOrder.utf8)) as? [String: Any])
                change(&object)
                return try RozoClient.order(from: JSONSerialization.data(withJSONObject: object))
            }
            func set(_ side: String, _ key: String, _ value: Any) throws -> RozoOrder {
                try with { object in
                    var part = object[side] as! [String: Any]
                    part[key] = value
                    object[side] = part
                }
            }
            let requested = Decimal(string: "0.01")!
            #expect(good.problems(recipient: main, requested: requested, config: config).isEmpty)
            #expect(!good.problems(recipient: Fixture.account, requested: requested, config: config).isEmpty)
            let refused = [
                try set("destination", "chainId", "8453"),
                try set("destination", "tokenAddress", "USDC:GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN"),
                try set("source", "chainId", "8453"),
                try set("source", "tokenAddress", "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"),
                try set("source", "receiverAddress", "0x1234"),
                try set("source", "amount", 0.07),
                try set("destination", "amount", 0.5),
            ]
            for order in refused {
                #expect(!order.problems(recipient: main, requested: requested, config: config).isEmpty)
            }
            // Un centime ajouté par ROZO pour distinguer deux commandes : accepté.
            #expect(try set("source", "amount", 0.02).problems(recipient: main, requested: requested, config: config).isEmpty)
        }
        // createOrder refuse une commande vers un autre destinataire : rien n'est montré
        do {
            let client = RozoClient(config: config)
            client.transport = response(200, Self.createdOrder)
            await #expect(throws: RozoError.self) {
                try await client.createOrder(amount: Decimal(string: "0.01")!, recipient: Fixture.account)
            }
            let order = try? await client.createOrder(amount: Decimal(string: "0.01")!, recipient: main)
            #expect(order?.id == "pay_7xGFFCtr1koYAmkGp1DNu9DL")
        }
    }

    // MARK: Écran N2

    private func model(_ scenario: MockRozo.Scenario = .normal, paidOnStellar: Bool = true) -> (RozoTransferModel, MockRozo) {
        let mock = MockRozo(scenario: scenario, delay: .zero)
        let verifier = MockRozoPayoutVerifier(paid: paidOnStellar)
        return (RozoTransferModel(client: mock, verifier: verifier, config: config, recipient: main, debounce: .zero, pollInterval: .zero), mock)
    }

    private func type(_ text: String, into model: RozoTransferModel) {
        for character in text {
            model.press(character == "." ? .decimal : .digit(Int(String(character))!))
        }
    }

    @Test("Parcours : montant hors bornes dit tout de suite (ni devis ni commande) ; puis devis, commande vérifiée, suivi jusqu'à l'arrivée")
    func happyPath() async throws {
        // Montant hors des bornes : dit tout de suite, pas de devis, pas de commande
        do {
            let (model, _) = model()
            type("2", into: model)
            #expect(model.quoteState == .failed(.tooHigh))
            #expect(!model.canCreateOrder)
        }
        // Devis, commande vérifiée, puis suivi jusqu'à l'arrivée
        do {
            let (model, _) = model()
            type("0.1", into: model)
            await model.refreshQuote()
            #expect(model.quoteState == .quoted(RozoQuote(sourceAmount: Decimal(string: "0.1")!, destinationAmount: Decimal(string: "0.1")!, fee: 0)))
            #expect(model.canCreateOrder)
            await model.createOrder()
            let order = try #require(model.order)
            #expect(order.status == .unpaid)
            #expect(order.sourceAmount == Decimal(string: "0.11"))
            await model.track()
            #expect(model.order?.status == .completed)
            #expect(model.order?.destinationTxHash != nil)
            #expect(model.isArrivalVerified)
        }
    }

    @Test("Commande renvoyée, expirée ou qui ne correspond pas : l'issue est dite (sans adresse de dépôt pour la dernière), on peut recommencer")
    func badEndings() async throws {
        // Commande renvoyée ou expirée : l'issue est dite, on peut recommencer
        do {
            for scenario in [MockRozo.Scenario.bounced, .expired] {
                let (model, _) = model(scenario)
                type("0.5", into: model)
                await model.refreshQuote()
                await model.createOrder()
                await model.track()
                #expect(model.order?.status == (scenario == .bounced ? .bounced : .expired))
                model.startOver()
                #expect(model.phase == .entry)
            }
            let now = Date(timeIntervalSince1970: 1_000)
            #expect(RozoTransferModel.remaining(until: now.addingTimeInterval(-5), now: now) == 0, "Le temps restant n'est jamais négatif")
            #expect(RozoTransferModel.remaining(until: nil, now: now) == nil)
        }
        // Commande qui ne correspond pas : l'écran le dit, sans adresse de dépôt
        do {
            let (model, _) = model(.mismatch)
            type("0.5", into: model)
            await model.refreshQuote()
            await model.createOrder()
            #expect(model.phase == .failed(.mismatch))
            #expect(model.order == nil)
        }
    }

    @Test("F6 : l'API ROZO dit « payé » mais aucun paiement n'existe sur Stellar → jamais « Arrived »")
    func lyingRozoIsNotEnough() async throws {
        let (model, _) = model(paidOnStellar: false)
        type("0.1", into: model)
        await model.refreshQuote()
        await model.createOrder()
        await model.track()
        // MockRozo annonce `payment_completed` avec un hash qui ne correspond à aucun paiement vérifié sur Stellar.
        #expect(model.order?.status == .completed)
        #expect(!model.isArrivalVerified)
        #expect(model.arrivalCheck == .notFound, "Dit « introuvable » après les essais, jamais « Arrived »")
    }

    // MARK: Vérification sur Stellar (F6)

    private static let payer = "GABWCTTOFK3TBVDLMVZER6JBXLOOCZ6PFDIUSYYU5GTJXP2CPMUYCQ37"
    private static let usdcSAC = Fixture.usdcSAC

    private static func event(contract: String = usdcSAC, hash: String, units: Int128, ledger: UInt32 = 5_222_790) -> ChimpDAO.SorobanClient.ContractEvent {
        let value = Data(try! XDREncoder.encode(ContractArgument.i128(units))).base64EncodedString()
        return ChimpDAO.SorobanClient.ContractEvent(id: "1", contractID: contract, ledger: ledger, ledgerClosedAt: "2026-10-16T07:58:57Z", transactionHash: hash, topics: [], value: value)
    }

    private final class FakeEvents: RozoTransferEvents {
        var events: [ChimpDAO.SorobanClient.ContractEvent] = []
        var latest: UInt32 = 5_223_000
        private(set) var asked: [(String, String, String)] = []
        func latestLedger() async throws -> UInt32 { latest }
        func transferEvents(token: String, from: String, to: String, startLedger: UInt32, endLedger: UInt32) async throws -> [ChimpDAO.SorobanClient.ContractEvent] {
            asked.append((token, from, to))
            return events.filter { $0.ledger >= startLedger && $0.ledger <= endLedger }
        }
    }

    @Test("F6 : le vrai paiement de ROZO du 2026-10-16 (0,1 USDC, e7f98fad…) est reconnu ; autre transaction, autre montant, autre contrat, ou d'avant la commande : non")
    func stellarVerification() async throws {
        let hash = "e7f98fad7c045eabaf0d036d4ef5defef29798be51d14f383dd959838cb10151"
        let order = MockRozo.order(status: .completed, amount: Decimal(string: "0.1")!, recipient: main, expiresAt: nil)
        let paid = RozoOrder(
            id: order.id, status: .completed, expiresAt: nil, sourceChainId: order.sourceChainId, sourceToken: order.sourceToken,
            sourceAmount: order.sourceAmount, depositAddress: order.depositAddress, destinationChainId: order.destinationChainId,
            destinationAddress: main, destinationToken: order.destinationToken, destinationAmount: Decimal(string: "0.1")!,
            destinationTxHash: hash, errorMessage: nil
        )
        let events = FakeEvents()
        let verifier = StellarRozoPayoutVerifier(events: events, usdc: Self.usdcSAC, payoutAccounts: [Self.payer])
        // La commande est créée au ledger 5 222 700 ; ROZO a payé au 5 222 790.
        let created: UInt32 = 5_222_700
        events.events = [Self.event(hash: hash, units: 1_000_000)]
        #expect(try await verifier.isPaid(paid, recipient: main, since: created))
        #expect(events.asked.first?.0 == Self.usdcSAC && events.asked.first?.1 == Self.payer && events.asked.first?.2 == main)
        // Revue de sécurité F-dcc4b757d5 : le même paiement ne paie pas une commande créée après lui.
        #expect(try await !verifier.isPaid(paid, recipient: main, since: 5_222_790))
        events.events = [Self.event(hash: "autre", units: 1_000_000)]
        #expect(try await !verifier.isPaid(paid, recipient: main, since: created))
        events.events = [Self.event(hash: hash, units: 999_999)]
        #expect(try await !verifier.isPaid(paid, recipient: main, since: created))
        events.events = [Self.event(contract: Fixture.xlmSAC, hash: hash, units: 1_000_000)]
        #expect(try await !verifier.isPaid(paid, recipient: main, since: created))
    }

    /// Revue de sécurité F-dcc4b757d5, du montant à l'arrivée : le vrai client, le vrai contrôle sur Stellar ; seuls l'API de
    /// ROZO et les événements sont simulés.
    @Test("« Arrived » n'est dit que du paiement de cette commande : ni d'un paiement du même montant dans le dernier ledger fermé avant elle, ni d'un montant que ROZO réduit une fois la commande faite, même payé sur Stellar")
    func onlyThisOrdersPayoutArrives() async throws {
        let hash = "e7f98fad7c045eabaf0d036d4ef5defef29798be51d14f383dd959838cb10151"
        let (created, quote) = (Self.createdOrder, Self.dryRun)
        for (ledger, amount, units, arrives) in [
            (UInt32(5_223_000), "0.01", Int128(100_000), false), (5_223_001, "0.01", 100_000, true), (5_223_001, "0.001", 10_000, false),
        ] {
            let completed = created.replacingOccurrences(of: "payment_unpaid", with: "payment_completed")
                .replacingOccurrences(of: #""amount":0.01}}"#, with: #""amount":\#(amount),"txHash":"\#(hash)"}}"#)
            let client = RozoClient(config: config)
            client.transport = { request in
                let body = request.httpMethod != "POST" ? completed : request.url?.query == nil ? created : quote
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let events = FakeEvents()
            let verifier = StellarRozoPayoutVerifier(events: events, usdc: Self.usdcSAC, payoutAccounts: [Self.payer])
            let model = RozoTransferModel(client: client, verifier: verifier, config: config, recipient: main, debounce: .zero, pollInterval: .zero)
            type("0.01", into: model)
            await model.refreshQuote()
            await model.createOrder()
            let order = try #require(model.order)
            events.latest += 10
            events.events = [Self.event(hash: hash, units: units, ledger: ledger)]
            for _ in 0..<RozoTransferModel.maximumArrivalChecks { await model.readOrder(order) }
            #expect(model.isArrivalVerified == arrives, "\(amount) USDC payé au ledger \(ledger)")
        }
    }
}
