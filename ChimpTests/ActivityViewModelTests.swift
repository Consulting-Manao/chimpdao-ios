import Foundation
import Testing
@testable import ChimpDAO

/// Session « Activity », étape 3 : l'onglet I1 (tickets par jour, montants, total du jour, filtres, paiement en attente,
/// états). Règles de Barth du 2026-09-30 : ce qui a réellement bougé, USDC en dollars, XLM en XLM, sans conversion ;
/// total du jour en dollars seulement si la journée ne contient que de l'USDC.
struct ActivityViewModelTests {
    static let main = "CMAIN"
    static let jungle = "CJUNGLE"
    static let banana = "CBANANA"
    static let maya = "GCQF355RQFN77CHM5DHEGK75FWVF26PUES6J6EMQ4U7BAD3E7ORDGXPO"
    static let drawers: [ActivityDrawer] = [.main(main), .card(jungle, name: "Jungle", color: .jungle), .card(banana, name: "Banana", color: .banana)]
    static let addresses = Set(drawers.map(\.address))
    static let us = Locale(identifier: "en_US")

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Paris")!
        return calendar
    }

    /// Mardi 30 septembre 2026, 15:00 à Paris.
    static let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 30, hour: 15))!

    static func at(_ daysAgo: Int, _ hour: Int) -> Date {
        calendar.date(byAdding: .day, value: -daysAgo, to: calendar.date(bySettingHour: hour, minute: 0, second: 0, of: now)!)!
    }

    static func transfer(_ id: String, _ from: String, _ to: String, _ code: String, _ amount: String, _ date: Date, local: Bool = false) -> ActivityRecord {
        ActivityRecord(id: "stellar:\(id)", event: .transfer, hash: id, from: from, to: to, assetCode: code, amount: Decimal(string: amount)!, at: date, isLocal: local)
    }

    static func card(_ id: String, _ date: Date) -> ActivityRecord {
        ActivityRecord(id: "stellar:\(id)", event: .cardAdded, hash: id, from: main, to: "", cardKey: "04aa", approvedBy: "04bb", at: date, isLocal: true)
    }

    // MARK: La liste

    @Test("La liste : montants tronqués jamais arrondis, total du jour, un ticket par journée, tiroir de chaque ligne, filtres")
    func list() throws {
        do {
            // USDC en dollars, XLM en XLM, 2 décimales au plus (tronquées), « + » et « − » typographique.
            #expect(ActivityViewModel.amountText(25, code: "USDC", sign: .negative, locale: Self.us) == "\u{2212}$25.00")
            #expect(ActivityViewModel.amountText(Decimal(string: "0.12")!, code: "USDC", sign: .positive, locale: Self.us) == "+$0.12")
            #expect(ActivityViewModel.amountText(Decimal(string: "0.1299999")!, code: "USDC", sign: nil, locale: Self.us) == "$0.12")
            #expect(ActivityViewModel.amountText(Decimal(string: "0.0012")!, code: "USDC", sign: .positive, locale: Self.us) == "+< $0.01")
            #expect(ActivityViewModel.amountText(Decimal(string: "1757.5")!, code: "XLM", sign: .positive, locale: Self.us) == "+1,757.5 XLM")
            #expect(ActivityViewModel.amountText(Decimal(string: "994.6196784")!, code: "XLM", sign: .negative, locale: Self.us) == "\u{2212}994.61 XLM")
            #expect(ActivityViewModel.amountText(Decimal(string: "0.0000001")!, code: "XLM", sign: nil, locale: Self.us) == "< 0.01 XLM")
            #expect(ActivityViewModel.amountText(1000, code: "XLM", sign: nil, locale: Self.us) == "1,000 XLM")
            // Le reçu : montant exact (7 décimales au plus).
            #expect(ActivityViewModel.amountText(Decimal(string: "0.1234567")!, code: "USDC", sign: nil, exact: true, locale: Self.us) == "$0.1234567")
            #expect(ActivityViewModel.amountText(Decimal(string: "0.0000001")!, code: "XLM", sign: nil, exact: true, locale: Self.us) == "0.0000001 XLM")
            #expect(ActivityViewModel.amountText(Decimal(string: "994.6196784")!, code: "XLM", sign: .negative, exact: true, locale: Self.us) == "\u{2212}994.6196784 XLM")
        }

        do {
            // Total du jour : que de l'USDC, en dollars ; sinon par actif ; un Move ne compte pas pour tous les tiroirs.
            let onlyUSDC = [
                Self.transfer("a", Self.jungle, Self.maya, "USDC", "25", Self.at(0, 14)),
                Self.transfer("b", Self.maya, Self.main, "USDC", "0.12", Self.at(0, 9)),
                Self.transfer("c", Self.main, Self.jungle, "USDC", "50", Self.at(0, 11)),
            ]
            let usdc = ActivityViewModel.net(of: onlyUSDC, filter: .all, addresses: Self.addresses, locale: Self.us)
            #expect(usdc?.text == "\u{2212}$24.88")
            #expect(usdc?.tone == .negative)
            let mixed = onlyUSDC + [Self.transfer("d", Self.maya, Self.jungle, "XLM", "1757.5", Self.at(0, 8))]
            let perAsset = ActivityViewModel.net(of: mixed, filter: .all, addresses: Self.addresses, locale: Self.us)
            #expect(perAsset?.text == "\u{2212}$24.88 · +1,757.5 XLM")
            #expect(perAsset?.tone == .neutral)
            let move = [Self.transfer("e", Self.main, Self.banana, "XLM", "2000", Self.at(0, 10))]
            #expect(ActivityViewModel.net(of: move, filter: .all, addresses: Self.addresses, locale: Self.us)?.text == "0 XLM")
            #expect(ActivityViewModel.net(of: [Self.card("f", Self.at(0, 12))], filter: .all, addresses: Self.addresses) == nil)
            // Le tiroir choisi : un Move en sort (−) ou y entre (+).
            #expect(ActivityViewModel.net(of: move, filter: .drawer(Self.banana), addresses: Self.addresses, locale: Self.us)?.text == "+2,000 XLM")
            #expect(ActivityViewModel.net(of: move, filter: .drawer(Self.main), addresses: Self.addresses, locale: Self.us)?.text == "\u{2212}2,000 XLM")
        }

        let cardName: (String) -> String? = { $0 == "04aa" ? "Leaf" : ($0 == "04bb" ? "Banana" : nil) }

        do {
            // Un ticket par journée, les plus récentes d'abord.
            let records = [
                Self.transfer("old", Self.maya, Self.banana, "XLM", "1000", Self.at(3, 10)),
                Self.transfer("t1", Self.jungle, Self.maya, "USDC", "25", Self.at(0, 14)),
                Self.card("y1", Self.at(1, 12)),
                Self.transfer("t2", Self.main, Self.jungle, "USDC", "50", Self.at(0, 11)),
            ]
            let tickets = ActivityViewModel.tickets(
                for: records, filter: .all, drawers: Self.drawers, cardName: cardName, calendar: Self.calendar, now: Self.now
            )
            #expect(tickets.map(\.title) == ["Today", "Yesterday", Self.at(3, 10).formatted(.dateTime.weekday(.wide))])
            #expect(tickets[0].rows.map(\.id) == ["stellar:t1", "stellar:t2"])
            #expect(tickets[1].rows.first?.title == "Leaf joined")
            #expect(tickets[1].rows.first?.stamp == .newCard)
            #expect(tickets[1].rows.first?.amount == nil)
            #expect(tickets[1].net == nil, "Une carte ajoutée seule : pas de total")
        }

        do {
            // Chaque ligne dit de quel tiroir elle parle ; un Move n'a ni « + » ni « − » ; le wallet d'une carte retirée : rien.
            func row(_ record: ActivityRecord) -> ActivityRow? {
                ActivityViewModel.row(for: record, drawers: Self.drawers, addresses: Self.addresses, cardName: cardName)
            }
            let sent = row(Self.transfer("a", Self.jungle, Self.maya, "USDC", "25", Self.at(0, 14)))
            #expect(sent?.meta.hasSuffix(" · from Jungle") == true)
            #expect(sent?.stamp == .paid)
            #expect(sent?.tone == .neutral)
            #expect(sent?.amount?.hasPrefix("\u{2212}") == true)

            let received = row(Self.transfer("b", Self.maya, Self.main, "XLM", "1000", Self.at(0, 9)))
            #expect(received?.meta.hasSuffix(" · into Main") == true)
            #expect(received?.stamp == .gotIt)
            #expect(received?.tone == .positive)
            #expect(received?.amount?.hasPrefix("+") == true)

            let moved = row(Self.transfer("c", Self.main, Self.jungle, "USDC", "50", Self.at(0, 11)))
            #expect(moved?.meta.hasSuffix(" · Main → Jungle") == true)
            #expect(moved?.stamp == .moved)
            #expect(moved?.amount?.hasPrefix("+") == false)
            #expect(moved?.amount?.hasPrefix("\u{2212}") == false)

            let joined = row(Self.card("d", Self.at(1, 12)))
            #expect(joined?.title == "Leaf joined")
            #expect(joined?.meta.hasSuffix(" · approved by Banana") == true)

            #expect(row(Self.transfer("e", "COLDPOCKET", Self.maya, "XLM", "1", Self.at(0, 1))) == nil, "Wallet d'une carte retirée : rien")
        }

        do {
            // Poussière : ce que quelqu'un d'autre verse sous 1 XLM (0,1 USDC) est replié, 1 XLM non. Un envoi ou un Move reste
            // une ligne, si petit soit-il. Le total du jour compte tout ce qui a bougé.
            let records = [
                Self.transfer("tiny", Self.maya, Self.main, "XLM", "0.9999999", Self.at(0, 14)),
                Self.transfer("cents", Self.maya, Self.jungle, "USDC", "0.0999999", Self.at(0, 13)),
                Self.transfer("one", Self.maya, Self.main, "XLM", "1", Self.at(0, 12)),
                Self.transfer("dime", Self.maya, Self.main, "USDC", "0.1", Self.at(0, 11)),
                Self.transfer("sent", Self.main, Self.maya, "XLM", "0.0000001", Self.at(0, 10)),
                Self.transfer("moved", Self.main, Self.jungle, "XLM", "0.5", Self.at(0, 9)),
            ]
            func ticket(_ filter: ActivityViewModel.Filter) throws -> ActivityTicket {
                try #require(ActivityViewModel.tickets(
                    for: ActivityViewModel.filtered(records, filter: filter, drawers: Self.drawers), filter: filter, drawers: Self.drawers,
                    cardName: cardName, calendar: Self.calendar, now: Self.now
                ).first)
            }
            let day = try ticket(.all)
            #expect(day.rows.map(\.record?.hash) == ["one", "dime", "sent", "moved"])
            #expect(day.dust.map(\.record?.hash) == ["tiny", "cents"])
            #expect(day.net == ActivityViewModel.net(of: records, filter: .all, addresses: Self.addresses)?.text)
            #expect(day.dustTotal == ActivityViewModel.net(of: Array(records.prefix(2)), filter: .all, addresses: Self.addresses)?.text)
            #expect(try ticket(.drawer(Self.jungle)).dust.map(\.record?.hash) == ["cents"])
        }

        do {
            // Filtre par tiroir : ses mouvements (dans les deux sens) ; les cartes ajoutées sous Main seulement.
            let records = [
                Self.transfer("a", Self.jungle, Self.maya, "USDC", "25", Self.at(0, 14)),
                Self.transfer("b", Self.main, Self.jungle, "USDC", "50", Self.at(0, 11)),
                Self.transfer("c", Self.maya, Self.banana, "XLM", "1", Self.at(0, 10)),
                Self.card("d", Self.at(1, 12)),
            ]
            func ids(_ filter: ActivityViewModel.Filter) -> [String] {
                ActivityViewModel.filtered(records, filter: filter, drawers: Self.drawers).map(\.hash)
            }
            #expect(ids(.all) == ["a", "b", "c", "d"])
            #expect(ids(.drawer(Self.jungle)) == ["a", "b"])
            #expect(ids(.drawer(Self.main)) == ["b", "d"])
            #expect(ids(.drawer(Self.banana)) == ["c"])
        }
    }

    // MARK: Chargement

    @Test("Chargement : le gardé tout de suite puis la chaîne, panne réseau, état vide, une seule lecture pour deux rafraîchissements, paiement en attente")
    func loading() async throws {
        do {
            // Ce qui est gardé s'affiche tout de suite ; la ligne du téléphone l'emporte.
            let source = FakeActivitySource()
            source.stored = AccountActivity(records: [Self.transfer("a", Self.jungle, Self.maya, "USDC", "25", Self.at(0, 14), local: true)])
            source.synced = AccountActivity(records: [
                ActivityRecord(id: "stellar:a:1", event: .transfer, hash: "a", from: Self.jungle, to: Self.maya, assetCode: "USDC", amount: 25, at: Self.at(0, 14), isLocal: false),
                Self.transfer("b", Self.maya, Self.main, "USDC", "1", Self.at(0, 9)),
            ])
            let model = ActivityViewModel(source: source, calendar: Self.calendar, now: { Self.now })
            source.onSync = { #expect(model.phase == .loaded && model.records.map(\.id) == ["stellar:a"], "Affiché avant la lecture") }
            await model.refresh()
            #expect(model.phase == .loaded)
            #expect(!model.isShowingStaleData)
            #expect(model.records.map(\.id).sorted() == ["stellar:a:1", "stellar:b"], "La source rend déjà l'historique fusionné")
            #expect(!model.isEmpty)
        }

        do {
            // Erreur réseau : rien de gardé, un échec ; des lignes gardées, le bandeau « données anciennes ».
            let empty = FakeActivitySource()
            empty.error = StellarError.rpc("offline")
            let first = ActivityViewModel(source: empty)
            await first.refresh()
            #expect(first.phase == .failed)

            let kept = FakeActivitySource()
            kept.stored = AccountActivity(records: [Self.transfer("a", Self.jungle, Self.maya, "USDC", "25", Self.at(0, 14))])
            kept.error = StellarError.rpc("offline")
            let second = ActivityViewModel(source: kept)
            await second.refresh()
            #expect(second.phase == .loaded)
            #expect(second.isShowingStaleData)
            #expect(second.records.count == 1)
        }

        do {
            // Aucun mouvement : l'état vide, après la lecture seulement.
            let model = ActivityViewModel(source: FakeActivitySource())
            #expect(!model.isEmpty)
            await model.refresh()
            #expect(model.isEmpty)
        }

        do {
            // Deux rafraîchissements en même temps : une seule lecture de la chaîne.
            let source = FakeActivitySource()
            source.delay = .milliseconds(50)
            let model = ActivityViewModel(source: source)
            async let a: Void = model.refresh()
            async let b: Void = model.refresh()
            _ = await (a, b)
            #expect(source.syncCount == 1)
        }

        do {
            // Paiement en attente : en haut avec son statut ; parti, il disparaît et l'envoi est dans l'historique.
            let source = FakeActivitySource()
            source.pendingSend = PendingSend(
                trace: PaymentTrace(token: "t", from: Self.main, destination: Self.maya, units: 250_000_000, nonce: 1, preparedAtLedger: 1, expirationLedger: 121),
                recipient: Self.maya, recipientName: nil, drawerTitle: "Main account", asset: "usdc", amount: 25, signedAt: Self.at(0, 14)
            )
            let end = Self.at(0, 15)
            source.check = .waiting(untilLedger: 121, estimatedEnd: end)
            let model = ActivityViewModel(source: source, calendar: Self.calendar, now: { Self.now })
            await model.refresh()
            let ticket = try #require(model.tickets.first)
            #expect(ticket.isPending)
            #expect(ticket.rows.first?.stamp == .pending)
            #expect(ticket.rows.first?.meta.hasSuffix("Wait until \(end.formatted(date: .omitted, time: .shortened))") == true)
            #expect(ticket.rows.first?.record == nil, "Il ouvre l'écran d'état d'Envoyer, pas un reçu")
            #expect(!model.isEmpty)

            model.filter = .drawer(Self.jungle)
            #expect(model.tickets.first?.isPending != true, "Pas sous un autre tiroir")
            model.filter = .all

            // Parti : la vraie source l'a écrit dans l'historique et effacé du téléphone.
            source.check = .sent(hash: "h")
            source.stored = AccountActivity(records: [Self.transfer("h", Self.main, Self.maya, "USDC", "25", Self.at(0, 14), local: true)])
            await model.refresh()
            #expect(model.pending == nil)
            #expect(model.records.map(\.hash).contains("h"))
        }
    }

    // MARK: Reçus (I1.1d)

    static let hash = "7b3e" + String(repeating: "0", count: 56) + "a91f"

    private func receiptModel() async -> ActivityViewModel {
        let source = FakeActivitySource()
        source.names = ["04aa": ("Leaf", .leaf), "04bb": ("Banana", .banana)]
        let model = ActivityViewModel(source: source, calendar: Self.calendar, now: { Self.now })
        await model.refresh()
        return model
    }

    @Test("Reçus d'un téléphone : envoi, « See the receipt » de C9, reçu, Move, carte ajoutée, copie, actif inconnu")
    func receipts() async throws {
        let model = await receiptModel()

        do {
            // Envoi : TO, FROM avec la couleur de la carte, montant exact, frais offerts, Confirmed, N° = ledger, Pay again.
            var record = Self.transfer("s", Self.jungle, Self.maya, "USDC", "25", Self.at(0, 14), local: true)
            record.hash = Self.hash
            record.ledger = 4_935_984
            let receipt = try #require(model.receipt(for: record, locale: Self.us))
            #expect(receipt.number == "N° 4935984")
            #expect(receipt.lines.map(\.id) == ["to", "from", "amount", "status"])
            #expect(receipt.lines[0].value == .text(SendReviewView.grouped(Self.maya)), "L'adresse en entier, comme à la vérification")
            #expect(receipt.lines[1].value == .drawer("Jungle's wallet", swatch: .card(.jungle)))
            #expect(receipt.lines[2].value == .text("25.00 USDC"))
            #expect(receipt.lines[3].value == .positive("Confirmed"))
            #expect(receipt.shortHash == "7b3e…a91f")
            #expect(receipt.total == "\u{2212}$25.00")
            #expect(receipt.stamp == .paid)
            #expect(receipt.send == SendPrefill(address: Self.maya, asset: .usdc, amount: 25), "Pay again : adresse, actif et montant")
            #expect(receipt.counterparty == ActivityReceipt.Counterparty(lineID: "to", address: Self.maya))
            #expect(receipt.explorerURL?.absoluteString.hasSuffix(Self.hash) == true)
            #expect(receipt.shareText.contains("25.00 USDC"))
            #expect(receipt.shareText.hasSuffix(Self.hash), "Le lien Stellar Expert en dernier, comme preuve")
        }

        do {
            // C9 « See the receipt » : la ligne d'historique de l'envoi, et le même reçu imprimé que dans l'Activity.
            let sent = SendReceipt(
                summary: SendSummary(
                    recipientAddress: Self.maya, recipientName: nil, drawerTitle: "Jungle's wallet", fromAddress: Self.jungle,
                    asset: .usdc, amount: 25, network: .testnet
                ),
                transactionHash: Self.hash, sentAt: Self.at(0, 14), explorerURL: nil
            )
            let record = sent.activityRecord
            #expect(record == .payment(hash: Self.hash, from: Self.jungle, to: Self.maya, assetCode: "USDC", amount: 25, at: Self.at(0, 14)))

            // Onglet jamais ouvert : les tiroirs sont lus sur le téléphone, sans réseau.
            let source = FakeActivitySource()
            let fresh = ActivityViewModel(source: source, calendar: Self.calendar, now: { Self.now })
            let printed = try #require(fresh.receipt(forSent: record, locale: Self.us))
            #expect(source.syncCount == 0)
            #expect(try #require(model.receipt(for: record, locale: Self.us)) == printed)
            #expect(printed.stamp == .paid)
            #expect(printed.send == SendPrefill(address: Self.maya, asset: .usdc, amount: 25))

            // La ligne gardée par le téléphone fait foi : elle a son N° une fois la chaîne relue.
            var stored = record
            stored.ledger = 4_935_984
            source.stored = AccountActivity(records: [stored])
            #expect(fresh.receipt(forSent: record, locale: Self.us)?.number == "N° 4935984")

            // Move : le même reçu que l'Activity, sans « Pay again ».
            let move = SendReceipt(
                summary: SendSummary(
                    recipientAddress: Self.jungle, recipientName: nil, drawerTitle: "Main account", fromAddress: Self.main,
                    asset: .xlm, amount: 5, network: .testnet
                ),
                transactionHash: "m0ve" + String(repeating: "0", count: 60), sentAt: Self.at(0, 15), explorerURL: nil
            )
            #expect(try #require(fresh.receipt(forSent: move.activityRecord, locale: Self.us)).send == nil)
        }

        do {
            // Montant reçu : FROM puis TO (Main), pas de frais (pas envoyé par ce téléphone), « Send back ».
            let receipt = try #require(model.receipt(for: Self.transfer("r", Self.maya, Self.main, "XLM", "1757.5", Self.at(0, 9)), locale: Self.us))
            #expect(receipt.lines.map(\.id) == ["from", "to", "amount", "status"])
            #expect(receipt.lines[0].value == .text(SendReviewView.grouped(Self.maya)), "Revue de sécurité H6-b : l'expéditeur en entier, à côté de « Copy »")
            #expect(receipt.lines[1].value == .drawer("Main account", swatch: .main))
            #expect(receipt.lines[2].value == .text("1,757.5 XLM"))
            #expect(receipt.total == "+1,757.5 XLM")
            #expect(receipt.totalTone == .positive)
            #expect(receipt.stamp == .gotIt)
            #expect(receipt.send == SendPrefill(address: Self.maya, asset: .xlm, amount: Decimal(string: "1757.5")!, isSendBack: true),
                    "Send back : renvoyer à l'expéditeur, même actif et même montant")
            #expect(receipt.counterparty == ActivityReceipt.Counterparty(lineID: "from", address: Self.maya))
            #expect(receipt.number == nil, "Ledger encore inconnu : pas de N°")
        }

        do {
            // Poussière : qui l'a versée, en entier, mais ni « Copy » ni « Send back » : l'adresse est peut-être là pour être
            // prise pour celle d'un contact.
            let receipt = try #require(model.receipt(for: Self.transfer("d", Self.maya, Self.main, "XLM", "0.0000001", Self.at(0, 9)), locale: Self.us))
            #expect(receipt.lines[0].value == .text(SendReviewView.grouped(Self.maya)))
            #expect(receipt.total == "+0.0000001 XLM")
            #expect(receipt.counterparty == nil)
            #expect(receipt.send == nil)
        }

        do {
            // Move : deux tiroirs, pas de « Pay again ». Carte ajoutée : CARD, ADDED TO, APPROVED BY, pas de TOTAL.
            let move = try #require(model.receipt(for: Self.transfer("m", Self.main, Self.banana, "XLM", "2000", Self.at(0, 10)), locale: Self.us))
            #expect(move.lines[0].value == .drawer("Main account", swatch: .main))
            #expect(move.lines[1].value == .drawer("Banana's wallet", swatch: .card(.banana)))
            #expect(move.stamp == .moved)
            #expect(move.send == nil)
            #expect(move.counterparty == nil, "Un Move ne va que vers ses propres tiroirs")

            let card = try #require(model.receipt(for: Self.card("c", Self.at(1, 12)), locale: Self.us))
            #expect(card.title == "Leaf joined")
            #expect(card.lines.map(\.id) == ["card", "added", "approved", "status"])
            #expect(card.lines[0].value == .drawer("Leaf", swatch: .card(.leaf)))
            #expect(card.lines[2].value == .drawer("Banana", swatch: .card(.banana)))
            #expect(card.total == nil)
            #expect(card.stamp == .newCard)
        }

        do {
            // « Copy » : le hash complet, « Copied! » pour ce reçu ; l'adresse complète, pas la courte.
            let clipboard = RecordingClipboard()
            model.clipboard = clipboard
            model.copyHash(Self.hash)
            #expect(clipboard.copied == [Self.hash])
            #expect(model.copied == .hash(Self.hash))
            #expect(model.copyCount == 1)
            model.copyAddress(Self.maya)
            #expect(clipboard.copied.last == Self.maya, "L'adresse complète, pas « GCQF…GXPO »")
            #expect(model.copied == .address(Self.maya))
            #expect(model.copyCount == 2)
        }

        do {
            // Send back d'un actif qu'on ne sait pas envoyer : pas de bouton ; Pay again : l'adresse seule.
            let received = try #require(model.receipt(for: Self.transfer("e", Self.maya, Self.main, "EURC", "3", Self.at(0, 9)), locale: Self.us))
            #expect(received.send == nil)
            let sent = try #require(model.receipt(for: Self.transfer("f", Self.main, Self.maya, "EURC", "3", Self.at(0, 9)), locale: Self.us))
            #expect(sent.send == SendPrefill(address: Self.maya))
        }
    }

    @Test("Reçus des protocoles : arrivées CCTP et ROZO, swap, dépôt et retrait du vault, clawback : les lignes, le sceau, ce que « again » propose")
    func integrationReceipts() async throws {
        let model = await receiptModel()
        let cctp = IntegrationConfig.testnet.cctp!
        let rozo = IntegrationConfig.testnet.rozo!
        let evm = "0x222650f98a19d45b1275842786d4319f5d39d55c"
        let vault = "CCLV4H7WTLJQ7ATLHBBQV2WW3OINF3FOY5XZ7VPHZO7NH3D2ZS4GFSF6"
        let label = ActivityRecord.VaultLabel(name: "DeFindex XLM", protocols: "DeFindex → Blend")

        var circle = try #require(ActivityRecord.classifyingArrivals(
            [Self.transfer("cctp", cctp.forwarder, Self.main, "USDC", "2", Self.at(0, 9))], forwarder: cctp.forwarder, drawers: [Self.main]
        ).first)
        circle.sourceChain = "Ethereum"
        circle.sourceAddress = evm
        circle.bridgeFee = 0

        let payer = try #require(rozo.payoutAccounts.first)
        let base = try #require(ActivityRecord.classifyingArrivals(
            [Self.transfer("rozo", payer, Self.main, "USDC", "0.1", Self.at(0, 9))],
            sources: ActivityRecord.arrivalSources(cctp: cctp, rozo: rozo), drawers: [Self.main]
        ).first)

        let swap = ActivityRecord.swap(
            hash: "abc", drawer: Self.main, venue: Self.maya, givenCode: "XLM", given: 400, receivedCode: "USDC",
            received: Decimal(string: "99.71")!, minimum: Decimal(string: "99.1816")!, protocolName: "Soroswap", at: Self.at(1, 18)
        )
        let deposit = ActivityRecord.vaultDeposit(
            hash: "d", drawer: Self.main, vault: vault, label: label, assetCode: "XLM", amount: 50, shares: Decimal(string: "0.0299819")!, at: Self.at(0, 9)
        )
        let withdrawal = ActivityRecord.vaultWithdraw(
            hash: "w", drawer: Self.main, vault: vault, label: label, assetCode: "XLM", received: Decimal(string: "10.02")!,
            shares: Decimal(string: "0.006")!, at: Self.at(0, 9)
        )
        let clawback = ActivityRecord(id: "c", event: .clawback, hash: "c", from: Self.main, to: "", assetCode: "CETES", amount: 30, at: Self.at(0, 9), isLocal: false)

        let cases: [(name: String, record: ActivityRecord, lines: [String], check: (ActivityReceipt) -> Void)] = [
            ("CCTP", circle, ["fromChain", "sender", "into", "amount", "bridgeFee", "via", "status"], { receipt in
                #expect(receipt.counterparty?.address == evm)
                #expect(receipt.lines[1].value == .text(SendReviewView.grouped(evm)), "En entier, à côté de « Copy »")
                #expect(receipt.again == nil)
                #expect(receipt.shareText.contains("arrived from Ethereum"))
            }),
            ("ROZO", base, ["fromChain", "into", "amount", "via", "status"], { receipt in
                #expect(receipt.counterparty == nil)
            }),
            ("swap", swap, ["in", "gave", "got", "minimum", "route", "protocol", "status"], { receipt in
                #expect(receipt.lines.first { $0.id == "got" }?.value == .positive("99.71 USDC"))
                #expect(receipt.lines.first { $0.id == "minimum" }?.value == .text("99.1816 USDC"))
                #expect(receipt.lines.first { $0.id == "route" }?.value == .text("XLM → USDC"))
                #expect(receipt.total == nil)
                #expect(receipt.stampAmounts.map(\.text) == ["\u{2212}400 XLM", "+99.71 USDC"])
                #expect(receipt.stamp == .swapped)
                #expect(receipt.send == nil)
                #expect(receipt.swap == SwapPrefill(drawerAddress: Self.main, given: .xlm, received: .usdc, amount: 400))
                #expect(receipt.shareText.contains("400 XLM for 99.71 USDC"))
            }),
            ("dépôt", deposit, ["from", "putIn", "shares", "vault", "protocols", "status"], { receipt in
                #expect(receipt.total == nil)
                #expect(receipt.stamp == .deposited)
                #expect(receipt.stampAmounts.map(\.text) == ["\u{2212}\(SendAsset.displayed(50, code: "XLM")) XLM"])
                #expect(receipt.again == .seePosition(PositionLink(drawerAddress: Self.main, place: vault, assetCode: "XLM")), "« See my position » (validé le 2026-10-15), dans le pot de ce vault")
                #expect(receipt.vaultProtocols == ["DeFindex", "Blend"] && receipt.vaultAsset == "XLM", "L'avertissement sous le reçu")
                #expect(!receipt.shareText.contains("%"), "Aucun taux, même dans le partage")
            }),
            ("retrait", withdrawal, ["backTo", "gaveBack", "got", "vault", "protocols", "status"], { receipt in
                #expect(receipt.stamp == .withdrawn)
                #expect(receipt.again == .seePosition(PositionLink(drawerAddress: Self.main, place: vault, assetCode: "XLM")), "La position du tiroir où l'argent est revenu")
                #expect(receipt.again?.sendPrefill == nil && receipt.again?.swapPrefill == nil, "Ni Envoyer ni Swap")
            }),
            ("clawback", clawback, ["by", "from", "amount", "status"], { receipt in
                #expect(receipt.again == nil)
                #expect(receipt.shareText.contains("Etherfuse took back"))
            }),
        ]
        for item in cases {
            let receipt = try #require(model.receipt(for: item.record, locale: Self.us), "\(item.name)")
            #expect(receipt.lines.map(\.id) == item.lines, "\(item.name)")
            item.check(receipt)
        }
    }
}

final class RecordingClipboard: AddressClipboard {
    private(set) var copied: [String] = []
    func copy(_ text: String) { copied.append(text) }
}

/// Fausse source de l'Activity.
final class FakeActivitySource: ActivityDataSource {
    let network = StellarNetwork.testnet
    var stored = AccountActivity()
    var synced: AccountActivity?
    var error: Error?
    var delay: Duration = .zero
    var onSync: () -> Void = {}
    var pendingSend: PendingSend?
    var check: PaymentCheck = .pending
    private(set) var syncCount = 0

    func drawers() -> [ActivityDrawer] { ActivityViewModelTests.drawers }
    var names: [String: (String, ChimpCardColor)] = [:]
    func cardName(key: String) -> String? { names[key]?.0 }
    func cardColor(key: String) -> ChimpCardColor? { names[key]?.1 }
    func storedActivity() -> AccountActivity { stored }

    func sync(onProgress: @escaping (AccountActivity) -> Void) async throws -> AccountActivity {
        syncCount += 1
        onSync()
        if delay > .zero { try await Task.sleep(for: delay) }
        if let error { throw error }
        return synced ?? stored
    }

    func checkPending(_ pending: PendingSend) async throws -> PaymentCheck { check }
    func explorerURL(transactionHash: String) -> URL? { URL(string: "https://stellar.expert/explorer/testnet/tx/\(transactionHash)") }
}
