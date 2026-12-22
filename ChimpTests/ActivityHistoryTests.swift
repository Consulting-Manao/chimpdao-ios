import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Session « Activity », étape 1 : historique lu sur la chaîne (`backfillChainHistory`, `lib/chain-history.ts`) et gardé
/// sur le téléphone (`lib/history.ts`). Vecteurs XDR calculés avec `@stellar/stellar-sdk` 17.0.1 (fonctions `symTopic` et
/// `addrTopic` du terminal) ; événements réels lus sur testnet le 2026-09-30 ; `card_added` : événement rendu par la
/// simulation de `add_card` sur le Main account `CCDO6J…DDYB` (rien d'envoyé).
struct ActivityHistoryTests {
    static let account = Fixture.account
    static let pocket = "CCGYGX2HBP464WZWXHHFOMS25CMIBKH3PUKOKRESOM3Z2W4UJRLLJ72Q"
    static let admin = "GBLWPGXVH47YGMODIUHZJ7FETRISFU3TB7JGADTRIMU36OLWJ7PYEZ6M"
    static let xlmSAC = Fixture.xlmSAC
    static let usdcSAC = Fixture.usdcSAC
    static let assets: [(code: String, contract: String)] = [("XLM", xlmSAC), ("USDC", usdcSAC)]
    static let assetMap = [xlmSAC: "XLM", usdcSAC: "USDC"]

    static let transferTopic = "AAAADwAAAAh0cmFuc2Zlcg=="
    static let accountTopic = "AAAAEgAAAAGG7yf2cZ81ZB/ZbEEJCf9nNzDsFZZDPxZBRNkhrPbokQ=="
    static let pocketTopic = "AAAAEgAAAAGNg19HC/nuWza5zlcyWuiYgKj7fRTlRJJzN51blExWtA=="
    static let adminTopic = "AAAAEgAAAAAAAAAAV2ea9T8/gzHDRQ+U/KScUSLTcw/SYA5xQym/OXZP34I="
    static let nativeTopic = "AAAADgAAAAZuYXRpdmUAAA=="
    static let usdcAssetTopic = "AAAADgAAAD1VU0RDOkdCQkQ0N0lGNkxXSzdQN01ERVZTQ1dSN0RQVVdWM05ZM0RUUUVWRkw0TkFUNEFRSDNaTExGTEE1AAAA"
    /// 10 000 000 000 stroops = 1000 XLM (financement du 2026-09-29).
    static let thousandXLM = "AAAACgAAAAAAAAAAAAAAAlQL5AA="
    /// 25 000 000 unités = 2,5.
    static let twoAndAHalf = "AAAACgAAAAAAAAAAAAAAAAF9eEA="
    static let zero = "AAAACgAAAAAAAAAAAAAAAAAAAAA="
    static let oneStroop = "AAAACgAAAAAAAAAAAAAAAAAAAAE="
    /// Valeur d'un `transfer` vers une adresse M (CAP-67) : `{ amount: 12345678, to_muxed_id: 42 }`.
    static let muxedValue = "AAAAEQAAAAEAAAACAAAADwAAAAZhbW91bnQAAAAAAAoAAAAAAAAAAAAAAAAAvGFOAAAADwAAAAt0b19tdXhlZF9pZAAAAAAFAAAAAAAAACo="
    static let cardAddedTopic = "AAAADwAAAApjYXJkX2FkZGVkAAA="
    /// `symTopic("add_card")` : nom de l'événement dans le contrat de compte à jour (e9e6c84).
    static let addCardTopic = "AAAADwAAAAhhZGRfY2FyZA=="
    /// `CardAdded { key: 04 07…07 }` tel que rendu par la simulation.
    static let cardAddedValue = "AAAAEQAAAAEAAAABAAAADwAAAANrZXkAAAAADQAAAEEEBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwAAAA=="
    static let cardAddedKey = "04" + String(repeating: "07", count: 64)

    /// L'événement réel du financement de testnet (ledger 4934237).
    static let funding = ChimpDAO.SorobanClient.ContractEvent(
        id: "0021192386545745920-0000000000", contractID: xlmSAC, ledger: 4_934_237, ledgerClosedAt: "2026-09-29T15:12:52Z",
        transactionHash: "d7b6b89580935e7617855d7d5136ae603603c9b19080c4c0d70075869ec7e425",
        topics: [transferTopic, adminTopic, accountTopic, nativeTopic], value: thousandXLM
    )

    static func transfer(
        id: String = "1-0", contract: String = xlmSAC, ledger: UInt32 = 100, hash: String = "h1",
        from: String = accountTopic, to: String = adminTopic, value: String = twoAndAHalf
    ) -> ChimpDAO.SorobanClient.ContractEvent {
        ChimpDAO.SorobanClient.ContractEvent(
            id: id, contractID: contract, ledger: ledger, ledgerClosedAt: "2026-09-30T10:00:00Z", transactionHash: hash,
            topics: [transferTopic, from, to, nativeTopic], value: value
        )
    }

    static func record(
        _ id: String, hash: String? = nil, from: String = account, to: String = admin, at: TimeInterval = 0, isLocal: Bool = false,
        amount: Decimal = 1
    ) -> ActivityRecord {
        ActivityRecord(
            id: id, event: .transfer, hash: hash ?? id, from: from, to: to, assetCode: "XLM", amount: amount,
            at: Date(timeIntervalSince1970: 1_790_000_000 + at), isLocal: isLocal
        )
    }

    private func records(_ events: [ChimpDAO.SorobanClient.ContractEvent], known: Set<String> = []) async -> [ActivityRecord] {
        await ChainActivityHistory.records(
            from: events, account: Self.account, drawers: [Self.account, Self.pocket], assets: Self.assetMap, known: known
        )
    }

    // MARK: Requête

    @Test("La requête : sujets identiques à symTopic et addrTopic du terminal (SDK JS 17.0.1), filtres par tiroir, au plus 5 par requête")
    func query() throws {
        #expect(ChainActivityHistory.transferTopic == Self.transferTopic)
        #expect(ChainActivityHistory.cardAddedTopic == Self.cardAddedTopic)
        #expect(ChainActivityHistory.addCardTopic == Self.addCardTopic)
        #expect(try ChainActivityHistory.addressTopic(Self.account) == Self.accountTopic)
        #expect(try ChainActivityHistory.addressTopic(Self.pocket) == Self.pocketTopic)
        #expect(try ChainActivityHistory.addressTopic(Self.admin) == Self.adminTopic)

        let two = try ChainActivityHistory.filterGroups(drawers: [Self.account, Self.pocket])
        #expect(two.count == 1)
        #expect(two[0].count == 2)
        #expect(two[0][0].topics!.map(\.segmentMatchers) == [
            [Self.transferTopic, Self.accountTopic, "*", "*"], [Self.transferTopic, "*", Self.accountTopic, "*"],
            [Self.transferTopic, Self.pocketTopic, "*", "*"], [Self.transferTopic, "*", Self.pocketTopic, "*"],
        ])
        #expect(two[0][0].contractIds == nil)
        #expect(two[0][1].topics!.map(\.segmentMatchers) == [[Self.cardAddedTopic], [Self.addCardTopic]])
        // Sans liste blanche (appel direct), pas de filtre clawback ; avec, un seul, limité à ses contrats.
        let withClawback = try ChainActivityHistory.filterGroups(drawers: [Self.account, Self.pocket], clawbackContracts: [Self.usdcSAC, Self.xlmSAC])
        #expect(withClawback[0].count == 3)
        #expect(withClawback[0][2].contractIds == [Self.usdcSAC, Self.xlmSAC])
        #expect(withClawback[0][2].topics!.map(\.segmentMatchers) == [[ChainActivityHistory.clawbackTopic, "*", "*"]])

        // Main + 9 cartes : 20 motifs = 4 filtres, + card_added = 5 filtres, une requête. Une carte de plus : deux requêtes.
        let ten = try ChainActivityHistory.filterGroups(drawers: [Self.account] + Array(repeating: Self.pocket, count: 9))
        #expect(ten.map(\.count) == [5])
        let eleven = try ChainActivityHistory.filterGroups(drawers: [Self.account] + Array(repeating: Self.pocket, count: 10))
        #expect(eleven.map(\.count) == [5, 1])
        #expect(eleven.flatMap { $0 }.allSatisfy { ($0.topics?.count ?? 0) <= 5 })
    }

    // MARK: Lecture des événements

    @Test("Lecture de la chaîne : le vrai financement, l'USDC, les faux paiements ignorés, card_added, le N° du reçu, le classement")
    func chainReading() async throws {
        let drawers: Set<String> = [Self.account, Self.pocket]

        // Événement réel : 1000 XLM de l'admin vers le Main account, ledger fermé le 2026-09-29 à 15:12:52 UTC.
        let rows = await records([Self.funding])
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.id == "stellar:d7b6b89580935e7617855d7d5136ae603603c9b19080c4c0d70075869ec7e425:0021192386545745920-0000000000")
        #expect(row.hash == Self.funding.transactionHash)
        #expect(row.event == .transfer)
        #expect(row.from == Self.admin)
        #expect(row.to == Self.account)
        #expect(row.assetCode == "XLM")
        #expect(row.amount == 1000)
        #expect(row.at == Date(timeIntervalSince1970: 1_790_694_772))
        #expect(!row.isLocal)
        #expect(row.kind(drawers: drawers) == .received)

        // L'actif vient du contrat émetteur, le montant est exact en unités de l'actif.
        let usdc = ChimpDAO.SorobanClient.ContractEvent(
            id: "1-0", contractID: Self.usdcSAC, ledger: 100, ledgerClosedAt: "2026-09-30T10:00:00Z", transactionHash: "h1",
            topics: [Self.transferTopic, Self.pocketTopic, Self.adminTopic, Self.usdcAssetTopic], value: Self.twoAndAHalf
        )
        let usdcRow = try #require(await records([usdc]).first)
        #expect(usdcRow.assetCode == "USDC")
        #expect(usdcRow.amount == Decimal(string: "2.5"))
        #expect(usdcRow.from == Self.pocket)

        // Ignorés : un « transfer » d'un autre contrat que les SAC XLM et USDC (faux paiement), une valeur en map
        // (adresse M, comme le terminal), une transaction déjà connue, aucun tiroir du compte, un transfert de 0 (n'importe qui
        // en publie au nom d'un autre : `StrangerTransfersStory`).
        let fake = Self.transfer(contract: "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI", from: Self.adminTopic, to: Self.accountTopic)
        #expect(await records([fake]).isEmpty)
        #expect(await records([Self.transfer(value: Self.muxedValue)]).isEmpty)
        #expect(await records([Self.funding], known: [Self.funding.transactionHash]).isEmpty)
        #expect(await records([Self.transfer(from: Self.adminTopic, to: Self.adminTopic)]).isEmpty)
        #expect(await records([Self.transfer(value: Self.zero)]).isEmpty)

        // card_added du Main account : la clé de la carte ; le nouveau contrat de compte l'appelle add_card ; émis par un autre contrat : ignoré.
        let added = ChimpDAO.SorobanClient.ContractEvent(
            id: "2-0", contractID: Self.account, ledger: 200, ledgerClosedAt: "2026-09-30T11:00:00Z", transactionHash: "hc",
            topics: [Self.cardAddedTopic], value: Self.cardAddedValue
        )
        let card = try #require(await records([added]).first)
        #expect(card.event == .cardAdded)
        #expect(card.cardKey == Self.cardAddedKey)
        #expect(card.from == Self.account)
        #expect(card.amount == nil)
        #expect(card.kind(drawers: drawers) == .cardAdded)
        let renamed = ChimpDAO.SorobanClient.ContractEvent(
            id: "2-1", contractID: Self.account, ledger: 201, ledgerClosedAt: "2026-09-30T11:00:00Z", transactionHash: "hc2",
            topics: [Self.addCardTopic], value: Self.cardAddedValue
        )
        #expect(try #require(await records([renamed]).first).cardKey == Self.cardAddedKey)
        let elsewhere = ChimpDAO.SorobanClient.ContractEvent(
            id: "3-0", contractID: Self.pocket, ledger: 200, ledgerClosedAt: "2026-09-30T11:00:00Z", transactionHash: "hd",
            topics: [Self.cardAddedTopic], value: Self.cardAddedValue
        )
        #expect(await records([elsewhere]).isEmpty)

        // N° du reçu : le ledger ; une ligne du téléphone le reçoit quand la chaîne montre sa transaction.
        #expect(row.ledger == 4_934_237)
        let local = Self.record("stellar:\(Self.funding.transactionHash)", hash: Self.funding.transactionHash, isLocal: true)
        #expect(local.ledger == nil)
        #expect(ChainActivityHistory.withLedgers([local, Self.record("other")], from: [Self.funding]).map(\.ledger) == [4_934_237, nil])

        // Classement : envoyé, reçu, Move dans les deux sens, étranger, carte ajoutée ; un transfert de 0 gardé par une
        // version d'avant n'est jamais « You paid », avec l'adresse d'un inconnu à copier.
        #expect(Self.record("a", from: Self.account, to: Self.admin).kind(drawers: drawers) == .sent)
        #expect(Self.record("z", from: Self.account, to: Self.admin, amount: 0).kind(drawers: drawers) == nil)
        #expect(Self.record("b", from: Self.admin, to: Self.account).kind(drawers: drawers) == .received)
        #expect(Self.record("c", from: Self.account, to: Self.pocket).kind(drawers: drawers) == .moved)
        #expect(Self.record("d", from: Self.pocket, to: Self.account).kind(drawers: drawers) == .moved)
        #expect(Self.record("e", from: Self.admin, to: "GOTHER").kind(drawers: drawers) == nil)
    }

    // MARK: Stockage (lib/history.ts)

    @Test("Une ligne par identifiant, la plus récente d'abord, 200 vraies lignes au plus, la poussière dans ses 200 places à elle ; la ligne écrite par le téléphone remplace celle de la chaîne")
    func merging() async throws {
        let merged = ActivityLog.merging([Self.record("a", at: 1)], [Self.record("a", at: 9), Self.record("b", at: 5)])
        #expect(merged.map(\.id) == ["a", "b"])
        #expect(merged.first?.at == Date(timeIntervalSince1970: 1_790_000_009))
        let many = (0..<250).map { Self.record("r\($0)", at: TimeInterval($0)) }
        let capped = ActivityLog.merging([], many)
        #expect(capped.count == 200)
        #expect(capped.first?.id == "r249")
        #expect(capped.last?.id == "r50")

        // Revue de sécurité H6-a : une pluie de poussière plus récente que tout ne fait oublier aucune vraie ligne d'un
        // historique plein, pas même un envoi minuscule (lu sur la chaîne, ou écrit par ce téléphone), et garde ses propres
        // places, les dernières arrivées d'abord.
        let stroop = Decimal(string: "0.0000001")!
        let sentElsewhere = try #require(await records([Self.transfer(value: Self.oneStroop)]).first)
        let full = [sentElsewhere] + capped.dropLast(2) + [Self.record("envoi", isLocal: true, amount: stroop)]
        let flood = (0..<250).map { Self.record("d\($0)", from: Self.admin, to: Self.account, at: TimeInterval(1_000_000 + $0), amount: stroop) }
        let flooded = ActivityLog.merging(full, flood)
        #expect(flooded.suffix(200) == full[...])
        #expect(flooded.prefix(200) == flood.reversed().prefix(200))

        let chain = Self.record("stellar:h1:1-0", hash: "h1", to: Self.admin)
        let local = Self.record("stellar:h1", hash: "h1", to: "MAQAA5L65LSYH7CQ3VTJ7F3HHLGCL3DSLAR2Y47263D56MNNGHSQSAAAAAAAAAAE2LP26", isLocal: true)
        let rows = ActivityLog.recordingLocal(local, into: [chain, Self.record("other")])
        #expect(rows.map(\.id).sorted() == ["other", "stellar:h1"])
        #expect(rows.first { $0.hash == "h1" }?.isLocal == true)
    }

    @Test("Un envoi confirmé est rangé avec son compte (adresse M exacte), relu à l'identique du fichier ; un fichier illisible est mis de côté")
    func storage() async throws {
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
        let m = "MAQAA5L65LSYH7CQ3VTJ7F3HHLGCL3DSLAR2Y47263D56MNNGHSQSAAAAAAAAAAE2LP26"
        session.recordActivity(.payment(
            hash: "abc", from: Self.pocket, to: m, assetCode: "USDC", amount: Decimal(string: "2.5")!, at: Date(timeIntervalSince1970: 5)
        ), account: Self.account)
        let sent = session.activity.activity(of: Self.account).records
        #expect(sent == [ActivityRecord(
            id: "stellar:abc", event: .transfer, hash: "abc", from: Self.pocket, to: m, assetCode: "USDC",
            amount: Decimal(string: "2.5")!, at: Date(timeIntervalSince1970: 5), isLocal: true
        )])
        #expect(sent.first?.kind(drawers: [Self.account, Self.pocket]) == .sent)
        #expect(session.activity.activity(of: Self.pocket).records.isEmpty)

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try FileActivityStore(network: .testnet, directory: directory)
        #expect(store.fileURL.lastPathComponent == "activity-testnet.json")
        #expect(try store.load() == ActivityLog())
        let row = try #require(await records([Self.funding]).first)
        try store.update(Self.account) {
            $0.records = [row]
            $0.coverage = ActivityCoverage(addresses: [Self.account], fromLedger: 1, toLedger: 2)
        }
        let reread = try FileActivityStore(network: .testnet, directory: directory)
        #expect(reread.activity(of: Self.account).records == [row])
        #expect(reread.activity(of: Self.pocket) == AccountActivity())

        try Data("pas du JSON".utf8).write(to: store.fileURL)
        #expect(try store.load() == ActivityLog())
        #expect(FileManager.default.fileExists(atPath: store.fileURL.appendingPathExtension("unreadable").path))
    }

    @Test("Garde-fou : aucun champ secret dans le fichier de l'historique")
    func noSecretFields() async throws {
        var log = ActivityLog()
        var card = try #require(await records([Self.funding]).first)
        card.event = .cardAdded
        card.cardKey = Self.cardAddedKey
        card.approvedBy = Self.cardAddedKey
        log.accounts[Self.account] = AccountActivity(records: [card], coverage: ActivityCoverage(addresses: [Self.account], fromLedger: 1, toLedger: 2))
        let json = String(decoding: try FileLocalWalletStore.encoder.encode(log), as: UTF8.self).lowercased()
        for word in ["secret", "seed", "private", "pin", "puk", "mnemonic"] {
            #expect(!json.contains("\"\(word)"), "champ « \(word) »")
        }
    }

    // MARK: Relecture de la fenêtre (sync)

    @Test("Première lecture : 12 tranches de 10 000 ledgers, la plus récente d'abord, progrès enregistré à chaque tranche")
    func firstSync() async throws {
        let source = FakeEventSource(latest: 200_000, events: [
            Self.transfer(id: "a", ledger: 199_990, hash: "ha"),
            Self.transfer(id: "b", ledger: 85_000, hash: "hb", from: Self.adminTopic, to: Self.pocketTopic),
            Self.transfer(id: "c", ledger: 70_000, hash: "hc"),
        ])
        var progress: [AccountActivity] = []
        let result = try await ChainActivityHistory(source: source, assets: Self.assets).sync(
            account: Self.account, drawers: [Self.pocket], activity: AccountActivity()
        ) { progress.append($0) }
        #expect(source.requests.map(\.start) == stride(from: 190_001, through: 80_001, by: -10_000).map { UInt32($0) })
        #expect(source.requests.first?.end == 200_000)
        #expect(source.requests.allSatisfy { $0.end - $0.start == 9_999 })
        #expect(progress.count == 12)
        #expect(progress.first?.records.map(\.hash) == ["ha"])
        #expect(result.records.map(\.hash).sorted() == ["ha", "hb"])
        #expect(result.coverage == ActivityCoverage(addresses: [Self.account, Self.pocket].sorted(), fromLedger: 80_001, toLedger: 200_000))
    }

    @Test("Lecture suivante : seulement les ledgers nouveaux, une transaction déjà connue n'est pas relue ; une carte de plus : toute la fenêtre")
    func nextSync() async throws {
        let source = FakeEventSource(latest: 200_050, events: [
            Self.transfer(id: "a", ledger: 200_010, hash: "ha"),
            Self.transfer(id: "b", ledger: 200_020, hash: "hb"),
        ])
        let known = Self.record("stellar:ha", hash: "ha", isLocal: true)
        // Gardée avant le « N° » du reçu (2026-09-30), hors de la mémoire du RPC : elle n'aura jamais de ledger.
        let legacy = Self.record("stellar:old:x", hash: "old")
        let before = AccountActivity(
            records: [known, legacy],
            coverage: ActivityCoverage(addresses: [Self.account, Self.pocket].sorted(), fromLedger: 80_001, toLedger: 200_000)
        )
        let result = try await ChainActivityHistory(source: source, assets: Self.assets).sync(
            account: Self.account, drawers: [Self.pocket], activity: before
        ) { _ in }
        #expect(source.requests.map { [$0.start, $0.end] } == [[200_001, 200_050]])
        #expect(result.records.map(\.id).sorted() == ["stellar:ha", "stellar:hb:b", "stellar:old:x"])
        #expect(result.coverage?.fromLedger == 80_001)
        #expect(result.coverage?.toLedger == 200_050)

        let widened = FakeEventSource(latest: 200_050, events: [])
        let oneDrawer = AccountActivity(records: [], coverage: ActivityCoverage(addresses: [Self.account], fromLedger: 80_001, toLedger: 200_000))
        _ = try await ChainActivityHistory(source: widened, assets: Self.assets).sync(
            account: Self.account, drawers: [Self.pocket], activity: oneDrawer
        ) { _ in }
        #expect(widened.requests.count == 12)
        #expect(widened.requests.first?.end == 200_050)
    }

    @Test("Requête refusée par le RPC : retentée (pauses de 1 s puis 2 s), puis la lecture continue")
    func retries() async throws {
        let source = FakeEventSource(latest: 20_000, events: [])
        source.failures = 2
        var history = ChainActivityHistory(source: source, assets: Self.assets)
        var pauses: [Duration] = []
        history.pause = { pauses.append($0) }
        let result = try await history.sync(account: Self.account, drawers: [], activity: AccountActivity()) { _ in }
        #expect(pauses == [.seconds(1), .seconds(2)])
        #expect(result.coverage?.fromLedger == 2)
    }

    @Test("RPC en panne : erreur tant que la tranche la plus récente n'est pas lue ; ensuite, les jours anciens attendent la lecture suivante, sans erreur")
    func failureKeepsProgress() async throws {
        let source = FakeEventSource(latest: 200_000, events: [Self.transfer(id: "a", ledger: 199_000, hash: "ha")])
        source.failAfter = 0
        var history = ChainActivityHistory(source: source, assets: Self.assets)
        history.pause = { _ in }
        await #expect(throws: StellarError.self) {
            _ = try await history.sync(account: Self.account, drawers: [], activity: AccountActivity()) { _ in }
        }

        source.failAfter = 3
        var saved = AccountActivity()
        let partial = try await history.sync(account: Self.account, drawers: [], activity: AccountActivity()) { saved = $0 }
        #expect(partial == saved)
        #expect(saved.records.map(\.hash) == ["ha"])
        #expect(saved.coverage?.fromLedger == 170_001)
        #expect(saved.coverage?.toLedger == 200_000)

        source.failAfter = nil
        source.requests = []
        let resumed = try await history.sync(account: Self.account, drawers: [], activity: saved) { _ in }
        #expect(source.requests.first?.end == 170_000)
        #expect(source.requests.count == 9)
        #expect(resumed.coverage?.fromLedger == 80_001)
    }

    /// Revue de sécurité H6-a : n'importe qui peut verser à un tiroir plus de transferts qu'une lecture du RPC n'en rend.
    /// Avec douze cartes, une tranche se lit en deux requêtes, et la pluie ne tombe que dans la première.
    @Test("Une pluie de transferts : lue par morceaux, chacun enregistré, sans rien perdre ni compter deux fois, et sans jamais arrêter la lecture des ledgers suivants ; dans le passé, la tranche est lue jusqu'au bout")
    func aFloodOfTransfersNeverStopsTheSync() async throws {
        let cards = try (1...12).map { try Data(repeating: $0, count: 32).encodeContractId() }
        let flooded = try ChainActivityHistory.addressTopic(cards[0])
        func flood(from ledger: UInt32) -> [ChimpDAO.SorobanClient.ContractEvent] {
            (1...70).map { Self.transfer(id: "\(ledger)-\($0)", ledger: ledger + UInt32($0), hash: "d\(ledger)-\($0)", from: Self.adminTopic, to: flooded) }
                + [Self.transfer(id: "\(ledger)", ledger: ledger + 60, hash: "m\(ledger)", from: Self.adminTopic, to: Self.accountTopic)]
        }
        let source = FakeEventSource(latest: 230_000, events: flood(from: 215_000))
        source.perPage = 1
        let history = ChainActivityHistory(source: source, assets: Self.assets)
        let first = try await history.sync(account: Self.account, drawers: cards, activity: AccountActivity()) { _ in }
        #expect(first.records.map(\.hash).sorted() == source.events.map(\.transactionHash).sorted())
        #expect(first.coverage?.fromLedger == 110_001)

        source.events += flood(from: 230_000)
        source.latest = 260_000
        var saved: [UInt32] = []
        let next = try await history.sync(account: Self.account, drawers: cards, activity: first) { saved.append($0.coverage?.toLedger ?? 0) }
        #expect(saved.first.map { $0 > 230_000 && $0 < 230_060 } == true, "Le premier morceau est enregistré au milieu de la pluie")
        #expect(next.records.map(\.hash).sorted() == source.events.map(\.transactionHash).sorted())
        #expect(next.coverage?.toLedger == 260_000)
    }

    @Test("Fenêtre du RPC plus courte que 7 jours : le plus ancien ledger gardé est lu dans le message réel, on repart de là sans erreur")
    func shortWindow() async throws {
        // Message rendu par le vrai RPC de testnet.
        let message = StellarError.rpc("-32600: startLedger must be within the ledger range: 4826245 - 4947204")
        #expect(ChainActivityHistory.oldestRetainedLedger(in: message) == 4_826_245)
        #expect(ChainActivityHistory.oldestRetainedLedger(in: StellarError.rpc("-32001: request exceeded processing limit threshold")) == nil)
        #expect(ChainActivityHistory.oldestRetainedLedger(in: CancellationError()) == nil)

        let source = FakeEventSource(latest: 200_000, events: [])
        source.oldest = 175_000
        let result = try await ChainActivityHistory(source: source, assets: Self.assets).sync(
            account: Self.account, drawers: [], activity: AccountActivity()
        ) { _ in }
        #expect(result.coverage?.fromLedger == 175_001)
        #expect(source.requests.allSatisfy { $0.start >= 175_001 })
        #expect(source.requests.last?.start == 175_001)
    }
}

/// Un nœud qui garde ces événements, lu par le vrai client (`SorobanClient.contractEvents` suit ses pages).
final class FakeEventSource: ActivityEventSource {
    struct Request: Equatable {
        let start: UInt32
        let end: UInt32
    }

    var latest: UInt32
    var events: [ChimpDAO.SorobanClient.ContractEvent]
    /// Plus ancien ledger gardé par le RPC.
    var oldest: UInt32 = 1
    /// Nombre de refus « processing limit » avant de répondre.
    var failures = 0
    /// Toutes les requêtes échouent après ce nombre de réponses réussies.
    var failAfter: Int?
    /// Événements rendus par page.
    var perPage = 1000
    var requests: [Request] = []
    private var answered = 0
    private lazy var node = ScriptedRPC.client { [unowned self] _, params in getEvents(params) }

    init(latest: UInt32, events: [ChimpDAO.SorobanClient.ContractEvent]) {
        self.latest = latest
        self.events = events
    }

    func latestLedger() async throws -> UInt32 { latest }

    func contractEvents(
        filters: [EventFilter], startLedger: UInt32, endLedger: UInt32, pageLimit: Int, partial: Bool
    ) async throws -> ChimpDAO.SorobanClient.EventRange {
        if startLedger < oldest {
            throw StellarError.rpc("-32600: startLedger must be within the ledger range: \(oldest) - \(latest)")
        }
        if failures > 0 {
            failures -= 1
            throw StellarError.rpc("-32001: request exceeded processing limit threshold")
        }
        if let failAfter, answered >= failAfter {
            throw StellarError.rpc("-32001: request exceeded processing limit threshold")
        }
        answered += 1
        requests.append(Request(start: startLedger, end: endLedger))
        return try await node.contractEvents(filters: filters, startLedger: startLedger, endLedger: endLedger, pageLimit: pageLimit, partial: partial)
    }

    /// `getEvents` : les événements aux sujets demandés, dans l'ordre des ledgers, depuis `startLedger` jusqu'avant
    /// `endLedger`, ou à la suite du curseur (son ledger, puis le rang du prochain événement).
    private func getEvents(_ params: [String: Any]) -> [String: Any] {
        let patterns = (params["filters"] as? [[String: Any]] ?? []).flatMap { $0["topics"] as? [[String]] ?? [] }
        let asked = events.filter { event in
            patterns.contains { $0.count == event.topics.count && zip($0, event.topics).allSatisfy { $0 == "*" || $0 == $1 } }
        }.sorted { $0.ledger < $1.ledger }
        let cursor = (params["pagination"] as? [String: Any])?["cursor"] as? String
        let from = cursor.flatMap { Int($0.split(separator: "-")[1]) }
            ?? asked.firstIndex { $0.ledger >= params["startLedger"] as? Int ?? 0 } ?? asked.count
        let last = (params["endLedger"] as? Int).map { UInt32($0) - 1 } ?? latest
        let page = asked[from...].prefix { $0.ledger <= last }.prefix(perPage)
        let reached = page.count == perPage ? page.last?.ledger ?? last : last
        return [
            "latestLedger": latest, "oldestLedger": oldest, "cursor": "\(UInt64(reached) << 32)-\(from + page.count)",
            "events": page.map { [
                "type": "contract", "ledger": $0.ledger, "ledgerClosedAt": $0.ledgerClosedAt, "contractId": $0.contractID, "id": $0.id,
                "topic": $0.topics, "value": $0.value, "txHash": $0.transactionHash,
            ] as [String: Any] },
        ]
    }
}
