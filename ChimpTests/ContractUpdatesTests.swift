import Foundation
import Testing
import stellarsdk
@testable import ChimpDAO

/// Mises à jour du code des contrats, étape 1 (lecture) : le jugement d'un contrat contre le code livré avec l'app, et le
/// décodage de `fleet()` (cas de `fleet.test.ts` du terminal, mêmes valeurs).
struct ContractUpdatesTests {
    // Trois versions publiées, de la plus ancienne à la plus récente ; une quatrième, publiée après l'app.
    static let r1 = String(repeating: "11", count: 32)
    static let r2 = String(repeating: "22", count: 32)
    static let r3 = String(repeating: "33", count: 32)
    static let r4 = String(repeating: "44", count: 32)
    static let stranger = String(repeating: "99", count: 32)

    let published = PublishedCode(head: r3, history: [r1, r2, r3])
    let chain = FleetTarget(head: r3, history: [r1, r2, r3])
    let fleetRef = ContractExecutable.fleet(owner: "CFACTORY", tag: "pocket")

    // MARK: updateStatus

    @Test("Ce que l'app propose : à jour sur la tête livrée, la tête livrée depuis une ou deux versions de retard, jamais un hash inconnu ; managed, sans wasm ; casse et 0x ignorés")
    func updateStatus() {
        let rows: [(String, ContractExecutable, UpdateStatus)] = [
            ("à jour", .wasm(hash: Self.r3), .upToDate(hash: Self.r3)),
            ("une version de retard", .wasm(hash: Self.r2), .available(from: Self.r2, to: Self.r3)),
            ("deux versions de retard : la tête, pas la suivante", .wasm(hash: Self.r1), .available(from: Self.r1, to: Self.r3)),
            ("hash jamais publié", .wasm(hash: Self.stranger), .custom(hash: Self.stranger)),
            ("suit la flotte", fleetRef, .managed),
            ("contrat sans wasm", .asset, .custom(hash: nil)),
            ("casse ignorée", .wasm(hash: Self.r3.uppercased()), .upToDate(hash: Self.r3)),
            ("préfixe 0x ignoré", .wasm(hash: "0x" + Self.r2), .available(from: Self.r2, to: Self.r3)),
        ]
        for (label, current, expected) in rows {
            #expect(ContractUpdates.status(published: published, chain: chain, current: current) == expected, Comment(rawValue: label))
        }
        #expect(ContractUpdates.normHash("0xABCD") == "abcd")
    }

    /// Revue de sécurité F-98949d6da3 : la cible ne vient jamais de la flotte lue. Une chaîne (ou un RPC qui ment) qui
    /// nomme une autre tête que celle livrée, ou aucune, retient la proposition : `appOutdated`, jamais `available` vers
    /// sa tête. Une version que seule la chaîne publie est en avance sur l'app, pas « custom ».
    @Test("La flotte lue ne choisit jamais la cible : une autre tête, la sienne, un retour en arrière ou aucune tête retiennent la proposition ; une version publiée après l'app attend l'app")
    func theChainNeverPicksTheTarget() {
        let rows: [(String, FleetTarget, ContractExecutable, UpdateStatus)] = [
            ("tête publiée après l'app", FleetTarget(head: Self.r4, history: [Self.r1, Self.r2, Self.r3, Self.r4]), .wasm(hash: Self.r2), .appOutdated(hash: Self.r2)),
            ("tête d'un RPC qui ment", FleetTarget(head: Self.stranger, history: [Self.r1, Self.stranger]), .wasm(hash: Self.r1), .appOutdated(hash: Self.r1)),
            ("retour en arrière de la chaîne", FleetTarget(head: Self.r2, history: [Self.r1, Self.r3, Self.r2]), .wasm(hash: Self.r1), .appOutdated(hash: Self.r1)),
            ("aucune tête", FleetTarget(head: nil, history: []), .wasm(hash: Self.r2), .appOutdated(hash: Self.r2)),
            ("code publié après l'app", FleetTarget(head: Self.r4, history: [Self.r3, Self.r4]), .wasm(hash: Self.r4), .appOutdated(hash: Self.r4)),
            ("à jour pour l'app, même si la chaîne a avancé", FleetTarget(head: Self.r4, history: [Self.r3, Self.r4]), .wasm(hash: Self.r3), .upToDate(hash: Self.r3)),
        ]
        for (label, chain, current, expected) in rows {
            #expect(ContractUpdates.status(published: published, chain: chain, current: current) == expected, Comment(rawValue: label))
        }
    }

    /// Un hash épinglé de nouveau passe en fin d'historique, sur le factory (UPGRADES.md) comme dans les enregistrements.
    @Test("Retour en arrière livré (R3 remplacé par R2, historique [R1, R3, R2]) : R2 est la cible, R3 est en retard")
    func rolledBack() {
        let rolledBack = PublishedCode(head: Self.r2, history: [Self.r1, Self.r3, Self.r2])
        let chain = FleetTarget(head: Self.r2, history: [Self.r1, Self.r3, Self.r2])
        let rows: [(ContractExecutable, UpdateStatus)] = [
            (.wasm(hash: Self.r3), .available(from: Self.r3, to: Self.r2)),
            (.wasm(hash: Self.r2), .upToDate(hash: Self.r2)),
        ]
        for (current, expected) in rows {
            #expect(ContractUpdates.status(published: rolledBack, chain: chain, current: current) == expected)
        }
    }

    // MARK: decodeFleetView

    static func bytes(_ hex: String) -> SCValXDR { .bytes(Data(hex: hex)!) }

    static func entry(_ key: String, _ value: SCValXDR) -> SCMapEntryXDR { SCMapEntryXDR(key: .symbol(key), val: value) }

    /// La réponse de `fleet()` telle que le contrat l'encode : une map aux clés triées.
    static let wire = SCValXDR.map([
        entry("account", .void),
        entry("account_history", .vec([])),
        entry("epoch", .u32(3)),
        entry("pocket", bytes(r3)),
        entry("pocket_history", .vec([bytes(r1), bytes(r2), bytes(r3)])),
    ])

    @Test("fleet() : la structure du factory, tête en dernier ; noms en camelCase acceptés ; une forme inattendue refusée, jamais lue « rien de publié »")
    func decodeView() throws {
        #expect(try FleetClient.decodeView(Self.wire) == FleetView(
            epoch: 3, pocket: Self.r3, account: nil, pocketHistory: [Self.r1, Self.r2, Self.r3], accountHistory: []
        ))

        let camel = SCValXDR.map([
            Self.entry("epoch", .u32(1)), Self.entry("pocket", .void), Self.entry("account", Self.bytes(Self.r1)),
            Self.entry("pocketHistory", .vec([])), Self.entry("accountHistory", .vec([Self.bytes(Self.r1)])),
        ])
        let view = try FleetClient.decodeView(camel)
        #expect(view.account == Self.r1)
        #expect(view.accountHistory == [Self.r1])

        let unexpected: [SCValXDR] = [
            .u32(7),
            .map([Self.entry("pocket", Self.bytes(Self.r3))]),
            .map([Self.entry("epoch", .u32(3)), Self.entry("pocket", .bytes(Data(repeating: 0, count: 31)))]),
            .map([Self.entry("epoch", .u32(3)), Self.entry("pocket_history", .string("nope"))]),
        ]
        for bad in unexpected {
            #expect(throws: FleetFormatError.self) { try FleetClient.decodeView(bad) }
        }
    }

    // MARK: readFleet

    /// Le factory tel que le RPC le rend : une valeur, ou l'échec de la simulation.
    struct Factory: ContractReading {
        let result: Result<SCValXDR, Error>
        func readValue(contract: String, function: String, arguments: [SCValXDR]) async throws -> SCValXDR { try result.get() }
    }

    static func fleet(_ result: Result<SCValXDR, Error>) async throws -> Fleet {
        try await FleetClient.readFleet(ChainFleetReader(reader: Factory(result: result), factory: "CFACTORY"))
    }

    /// Un refus de `fleet()` ne se lit jamais « ancien factory » : une cible prise ailleurs que sur la chaîne proposerait
    /// à un compte sur la tête de revenir à un code plus ancien.
    @Test("readFleet : les historiques, tête en dernier ; un refus du contrat comme une panne de transport remonte, sans cible de repli")
    func readFleet() async throws {
        #expect(try await Self.fleet(.success(Self.wire)) == Fleet(
            epoch: 3,
            pocket: FleetTarget(head: Self.r3, history: [Self.r1, Self.r2, Self.r3]),
            account: FleetTarget(head: nil, history: [])
        ))
        for error in [StellarError.simulationFailed("HostError: Error(WasmVm, MissingValue)"), .rpc("fetch failed")] {
            await #expect(throws: error) { try await Self.fleet(.failure(error)) }
        }
    }

    // MARK: readExecutables, wasmState

    final class FakeLedger: LedgerEntryReading {
        var latest: UInt32 = 500
        var stored: [String: (data: LedgerEntryDataXDR?, liveUntil: UInt32?)] = [:]
        private(set) var requests: [[String]] = []

        func latestLedger() async throws -> UInt32 { latest }
        func entries(_ base64Keys: [String]) async throws -> [(key: String, data: LedgerEntryDataXDR?, liveUntil: UInt32?)] {
            requests.append(base64Keys)
            return base64Keys.compactMap { key in stored[key].map { (key: key, data: $0.data, liveUntil: $0.liveUntil) } }
        }
    }

    static let a = "CDWPHF7DRJ37GLFZGQDSO6RTX4QR75WTNKJUMFJRETQLIOAHFBU6RGYR"
    static let b = "CDGFNWFN7ZKU4XDPNXOGDQ4JZ7SZCMXLL3PYFESOCCA2L5DM3ZBCPEKC"
    static let c = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"

    static func instance(_ contract: String, _ executable: ContractExecutableXDR) throws -> LedgerEntryDataXDR {
        .contractData(ContractDataEntryXDR(
            ext: .void, contract: try SCAddressXDR(contractId: contract), key: .ledgerKeyContractInstance,
            durability: .persistent, val: .contractInstance(SCContractInstanceXDR(executable: executable))
        ))
    }

    static func key(_ contract: String) throws -> String { try FleetClient.instanceKey(contract).xdrEncoded! }

    @Test("Code de plusieurs contrats en UNE requête, chacun rendu à son adresse ; un contrat sans instance vivante est absent, jamais deviné")
    func readExecutables() async throws {
        let ledger = FakeLedger()
        ledger.stored[try Self.key(Self.a)] = (try Self.instance(Self.a, .wasm(WrappedData32(Data(hex: Self.r2)!))), 900)
        ledger.stored[try Self.key(Self.b)] = (try Self.instance(Self.b, .externalRef(
            ContractExecutableExternalRefXDR(executableOwner: try SCAddressXDR(contractId: Self.a), tag: "pocket")
        )), 900)
        ledger.stored[try Self.key(Self.c)] = (try Self.instance(Self.c, .token), 900)
        let got = try await FleetClient.readExecutables([Self.a, Self.b, Self.c], reader: ledger)
        #expect(got[Self.a] == .wasm(hash: Self.r2))
        #expect(got[Self.b] == .fleet(owner: Self.a, tag: "pocket"))
        #expect(got[Self.c] == .asset)
        #expect(ledger.requests.count == 1)

        // Un contrat sans instance vivante est absent du résultat, jamais deviné.
        let sparse = FakeLedger()
        sparse.stored[try Self.key(Self.a)] = (try Self.instance(Self.a, .wasm(WrappedData32(Data(hex: Self.r1)!))), 900)
        #expect(try await FleetClient.readExecutables([Self.a, Self.b], reader: sparse).keys.sorted() == [Self.a])
    }

    @Test("Une très grande demande est coupée sous la limite de clés du RPC")
    func chunks() async throws {
        let ledger = FakeLedger()
        let many = (0..<150).map { i in
            try! ContractIdUtils.deriveContractId(
                deployer: try SCAddressXDR(contractId: Self.a), salt: Data(repeating: UInt8(i), count: 32), network: .testnet
            )
        }
        _ = try await FleetClient.readExecutables(many, reader: ledger)
        #expect(ledger.requests.map(\.count) == [100, 50])
    }

    static func codeEntry(liveUntil: UInt32?) -> (data: LedgerEntryDataXDR?, liveUntil: UInt32?) { (nil, liveUntil) }

    @Test("Code d'une version : vivant tant que son TTL est devant le ledger ; archivé après ; TTL 0 = vivant ; absent")
    func wasmState() async throws {
        let ledger = FakeLedger()
        let key = try FleetClient.codeKey(Self.r1).xdrEncoded!
        ledger.stored[key] = Self.codeEntry(liveUntil: 900)
        #expect(try await FleetClient.wasmState(Self.r1, reader: ledger) == .live)
        ledger.stored[key] = Self.codeEntry(liveUntil: 100)
        #expect(try await FleetClient.wasmState(Self.r1, reader: ledger) == .archived)
        ledger.stored[key] = Self.codeEntry(liveUntil: 0)
        #expect(try await FleetClient.wasmState(Self.r1, reader: ledger) == .live)
        ledger.stored = [:]
        #expect(try await FleetClient.wasmState(Self.r1, reader: ledger) == .missing)
    }

    /// Clés du ledger comparées à `@stellar/stellar-sdk` 14.1.1 (`LedgerKey.contractData(… instance, persistent)` et
    /// `LedgerKey.contractCode`) pour le vault XLM `CCLV4H7W…` et son code (`f345228d…`, relevé sur testnet le 2026-10-15).
    @Test("Clés de l'instance et du code : identiques au SDK JS")
    func ledgerKeys() throws {
        let vault = "CCLV4H7WTLJQ7ATLHBBQV2WW3OINF3FOY5XZ7VPHZO7NH3D2ZS4GFSF6"
        #expect(try FleetClient.instanceKey(vault).xdrEncoded == "AAAABgAAAAGXXh/2mtMPgms4Qwrq1tuQ0uyux2+f1efLvtPsesy4YgAAABQAAAAB")
        #expect(try FleetClient.codeKey("f345228dca59c6605789620e9ec62ff4847a0927c33dac7581a955fe746016be").xdrEncoded == "AAAAB/NFIo3KWcZgV4liDp7GL/SEegknwz2sdYGpVf50YBa+")
    }
}
