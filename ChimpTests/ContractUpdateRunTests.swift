import Foundation
import Testing
import stellarsdk
@testable import ChimpDAO

/// Mises à jour du code, étape 2 : la logique de `update-run.ts` (lire, s'arrêter si c'est déjà là, refuser ce qui ne
/// peut pas se faire, envoyer, relire) et les appels de chaque route (`accountHopCalls`, `update`, `upgrade`).
struct ContractUpdateRunTests {
    static let account = Fixture.account
    static let pocket = "CDGFNWFN7ZKU4XDPNXOGDQ4JZ7SZCMXLL3PYFESOCCA2L5DM3ZBCPEKC"
    static let factory = "CDWPHF7DRJ37GLFZGQDSO6RTX4QR75WTNKJUMFJRETQLIOAHFBU6RGYR"
    static let router = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"
    static let old = String(repeating: "11", count: 32)
    static let head = String(repeating: "33", count: 32)

    let target = UpdateTarget(kind: .account, address: account, wasmHash: head)
    let published = PublishedCode(head: head, history: [old, head])

    /// Une chaîne scriptée : les codes lus, dans l'ordre (le dernier se répète), si le code de la version y est, et la tête
    /// de compte que nomme sa flotte.
    final class FakeChain: UpdateChainReading {
        var executables: [Result<ContractExecutable, Error>]
        var installed: Bool
        var accountHead: String?
        private(set) var reads = 0

        init(_ executables: [Result<ContractExecutable, Error>], installed: Bool = true, accountHead: String? = ContractUpdateRunTests.head) {
            self.executables = executables
            self.installed = installed
            self.accountHead = accountHead
        }

        func executable(of address: String) async throws -> ContractExecutable {
            defer { reads += 1 }
            return try executables[min(reads, executables.count - 1)].get()
        }

        func isInstalled(_ hash: String) async throws -> Bool { installed }

        func fleet() async throws -> Fleet {
            Fleet(
                epoch: 1, pocket: FleetTarget(head: nil, history: []),
                account: FleetTarget(head: accountHead, history: [ContractUpdateRunTests.old] + [accountHead].compactMap { $0 })
            )
        }
    }

    // MARK: Avant le tap

    /// Revue de sécurité H5-b : la cible vient de la dernière lecture de l'écran. Juste avant la vérification, le contrat
    /// et la flotte sont relus et jugés de nouveau contre le code livré : une chaîne qui a changé de tête, un contrat passé
    /// sur un code jamais publié, ou une cible qui n'est pas la tête livrée, et rien n'est signé.
    @Test("Avant le tap : déjà sur la version, rien à signer ; plus ancienne, à faire ; suit la flotte, code de la version absent, chaîne qui a changé de tête, code jamais publié ou cible qui n'est pas la tête livrée : refus (sinon échec ou mauvaise signature après le tap)")
    func preflight() async throws {
        let stranger = String(repeating: "99", count: 32)
        let rows: [(String, UpdateTarget, FakeChain, Result<UpdateRun.Preflight, UpdateError>)] = [
            ("déjà sur la version", target, FakeChain([.success(.wasm(hash: Self.head.uppercased()))]), .success(.current)),
            ("version plus ancienne", target, FakeChain([.success(.wasm(hash: Self.old))]), .success(.needed)),
            ("suit la flotte : pas de code à lui", target, FakeChain([.success(.fleet(owner: Self.factory, tag: "pocket"))]), .failure(.followsFleet)),
            ("code absent", target, FakeChain([.success(.wasm(hash: Self.old))], installed: false), .failure(.wasmMissing(hash: Self.head))),
            ("la chaîne nomme une autre tête", target, FakeChain([.success(.wasm(hash: Self.old))], accountHead: stranger), .failure(.notOffered)),
            ("la chaîne ne nomme aucune tête", target, FakeChain([.success(.wasm(hash: Self.old))], accountHead: nil), .failure(.notOffered)),
            ("contrat passé sur un code jamais publié", target, FakeChain([.success(.wasm(hash: stranger))]), .failure(.notOffered)),
            ("cible qui n'est pas la tête livrée", UpdateTarget(kind: .account, address: Self.account, wasmHash: stranger), FakeChain([.success(.wasm(hash: Self.old))]), .failure(.notOffered)),
        ]
        for (label, target, chain, expected) in rows {
            let got: Result<UpdateRun.Preflight, UpdateError>
            do { got = .success(try await UpdateRun.preflight(target, published: published, chain: chain)) } catch let error as UpdateError { got = .failure(error) }
            #expect(got == expected, Comment(rawValue: label))
        }
    }

    // MARK: Après le tap

    private func run(_ chain: FakeChain, send: @escaping () async throws -> String) async throws -> UpdateOutcome {
        try await UpdateRun.sendAndConfirm(target, chain: chain, send: send, sleep: { _ in })
    }

    @Test("Après le tap : envoyée et relue, mise à jour ; jamais relue, « pas vérifiée », jamais « réussie » ; un refus remonte ; une erreur ambiguë est relue plus longtemps")
    func sendAndConfirm() async throws {
        let updated = FakeChain([.success(.wasm(hash: Self.head))])
        #expect(try await run(updated) { "abc" } == .updated(transactionHash: "abc"))
        #expect(updated.reads == 1)

        let hiccup = FakeChain([.success(.wasm(hash: Self.old)), .failure(StellarError.rpc("hiccup")), .success(.wasm(hash: Self.head))])
        #expect(try await run(hiccup) { "abc" } == .updated(transactionHash: "abc"))
        #expect(hiccup.reads == 3)

        let unverified = FakeChain([.success(.wasm(hash: Self.old))])
        await #expect(throws: UpdateError.unverified(hash: Self.head, transactionHash: "abc")) {
            try await self.run(unverified) { "abc" }
        }
        #expect(unverified.reads == UpdateRun.readbackTries)

        let refused = FakeChain([.success(.wasm(hash: Self.old))])
        await #expect(throws: StellarError.transactionFailed(hash: "abc", detail: "no")) {
            try await self.run(refused) { throw StellarError.transactionFailed(hash: "abc", detail: "no") }
        }
        #expect(refused.reads == 1)

        let landed = FakeChain([.success(.wasm(hash: Self.old)), .success(.wasm(hash: Self.old)), .success(.wasm(hash: Self.head))])
        #expect(try await run(landed) { throw StellarError.notConfirmed(hash: "abc") } == .updated(transactionHash: nil))
        #expect(landed.reads == 3)

        let neverLanded = FakeChain([.success(.wasm(hash: Self.old))])
        await #expect(throws: StellarError.sendUnanswered(hash: "abc", detail: "timeout")) {
            try await self.run(neverLanded) { throw StellarError.sendUnanswered(hash: "abc", detail: "timeout") }
        }
        #expect(neverLanded.reads == UpdateRun.ambiguousTries)
        #expect(UpdateRun.isAmbiguous(StellarError.notConfirmed(hash: "x")))
        #expect(!UpdateRun.isAmbiguous(StellarError.transactionFailed(hash: "x", detail: "no")))
    }

    @Test("Wallet d'une carte mis à jour, l'apply qu'il pouvait devoir refusé : la mise à jour reste faite et l'erreur le dit, ou combien il manque au compte de frais ; « Check again » le refait ; un compte ou un choix n'en paie pas ; payé seulement tant que la chaîne nomme la version que la carte vient d'accepter")
    func pocketApplyOwed() async throws {
        let pocket = UpdateTarget(kind: .pocket, address: Self.pocket, wasmHash: Self.head)
        let outcome = try await UpdateRun.sendAndConfirm(pocket, chain: FakeChain([.success(.wasm(hash: Self.head))]), send: { "abc" }, sleep: { _ in })
        #expect(outcome == .updated(transactionHash: "abc"))
        await #expect(throws: UpdateError.applyOwed(transactionHash: "abc")) {
            try await UpdateRun.applyOwed(pocket, transactionHash: "abc", chainHead: { Self.head }) { throw StellarError.rpc("timeout") }
        }
        let short = FeeAccountError.needsMore("G", fee: 160_000_000, add: 160_000_000, renews: true)
        await #expect(throws: short) {
            try await UpdateRun.applyOwed(pocket, transactionHash: "abc", chainHead: { Self.head }) { throw short }
        }
        var applied = 0
        try await UpdateRun.applyOwed(pocket, transactionHash: nil, chainHead: { Self.head.uppercased() }) { applied += 1 }
        try await UpdateRun.applyOwed(target, transactionHash: "abc", chainHead: { Self.head }) { applied += 1 }
        let policy = UpdateTarget(kind: .pocket, address: Self.pocket, wasmHash: Self.head, managed: false)
        try await UpdateRun.applyOwed(policy, transactionHash: nil, chainHead: { Self.head }) { applied += 1 }
        // Revue de sécurité H5-b : une publication plus récente, et l'apply figerait le wallet sur elle.
        for moved in [String(repeating: "44", count: 32), nil] {
            try await UpdateRun.applyOwed(pocket, transactionHash: "abc", chainHead: { moved }) { applied += 1 }
        }
        #expect(applied == 1)
    }

    // MARK: Routes

    static func calls(_ route: PreparedUpdate.Route, kind: ContractComponent = .account) throws -> (root: ContractCall, legs: [ContractCall]?) {
        let address = kind == .pocket ? pocket : account
        return try ContractUpdateClient.calls(
            for: route, target: UpdateTarget(kind: kind, address: address, wasmHash: head), factory: factory, router: router
        )
    }

    static let upgradeCall = ContractCall(contract: account, function: "upgrade", arguments: [.bytes(Data(hex: head)!)])

    @Test("Compte v1 : upgrade(hash) puis set_factory(factory de Config/), un seul lot du router signé par le compte")
    func hopCalls() throws {
        let (root, legs) = try Self.calls(.accountHop)
        let setFactory = ContractCall(contract: Self.account, function: "set_factory", arguments: [try ContractArgument.address(Self.factory)])
        #expect(legs == [Self.upgradeCall, setFactory])
        #expect(root == (try RouterBatch.call(router: Self.router, caller: Self.account, legs: [Self.upgradeCall, setFactory])))
        // L'arbre signé : le lot, et sous lui les deux jambes du compte, rien d'autre.
        let tree = try IntegrationCallClient.declaredInvocation(
            call: root, legs: legs, authorizer: .account(Self.account), shape: CardLifecycleShape(pocket: nil, account: Self.account)
        )
        let expected = try root.invocation(subInvocations: [Self.upgradeCall.invocation(), setFactory.invocation()])
        #expect(try XDREncoder.encode(tree) == XDREncoder.encode(expected))
    }

    @Test("Compte v2 : set_factory puis update() en un lot si le compte n'a pas de factory, sinon update() sans argument ; wallet d'une carte : upgrade(hash) sur la Pocket")
    func otherRoutes() throws {
        let (_, legs) = try Self.calls(.accountSetFactoryThenUpdate)
        #expect(legs?.map(\.function) == ["set_factory", "update"])
        let update = try Self.calls(.accountUpdate)
        #expect(update.root == ContractCall(contract: Self.account, function: "update", arguments: []))
        #expect(update.legs == nil)
        let pocket = try Self.calls(.pocketUpgrade, kind: .pocket)
        #expect(pocket.root == ContractCall(contract: Self.pocket, function: "upgrade", arguments: [.bytes(Data(hex: Self.head)!)]))
    }

    /// `update()` et un changement de politique installent le code que désigne le factory du compte. Un signataire volé,
    /// retiré depuis, a pu en laisser un autre.
    @Test("Compte qui suit un autre factory que celui de Config/ : ni mise à jour ni changement de politique ne se signe, et l'app ne paie pas l'apply")
    func foreignFactory() async throws {
        struct FakeAccount: ContractReading {
            let factory: String
            func readValue(contract: String, function: String, arguments: [SCValXDR]) async throws -> SCValXDR {
                function == "version" ? .u32(2) : try ContractArgument.address(factory)
            }
        }
        let config = ChimpNetworkConfig.testnet
        func updates(factory: String) -> ContractUpdateClient {
            ContractUpdateClient(client: SorobanClient(config: config), config: config, reader: FakeAccount(factory: factory))
        }
        func target(managed: Bool?) -> UpdateTarget {
            UpdateTarget(kind: .account, address: Self.account, wasmHash: Self.head, managed: managed)
        }
        for managed in [nil, true, false] {
            await #expect(throws: UpdateError.self) { try await updates(factory: Self.pocket).route(for: target(managed: managed)) }
        }
        let fee = try FeeAccount(seed: Data(repeating: 7, count: 32))
        await #expect(throws: UpdateError.self) { try await updates(factory: Self.pocket).check(target(managed: true), fee: fee) }
        #expect(try await updates(factory: Self.factory).route(for: target(managed: nil)) == .accountUpdate)
        #expect(try await updates(factory: Self.factory).route(for: target(managed: true)) == .setPolicy(managed: true))
    }

    @Test("La forme d'une carte ne réclame que ses propres contrats, par adresse ET fonction")
    func lifecycleShape() {
        let shape = CardLifecycleShape(pocket: Self.pocket, account: Self.account)
        #expect(shape.signer(of: ContractCall(contract: Self.account, function: "update", arguments: [])) == Self.account)
        #expect(shape.signer(of: ContractCall(contract: Self.pocket, function: "upgrade", arguments: [])) == Self.pocket)
        #expect(shape.signer(of: ContractCall(contract: Self.pocket, function: "update", arguments: [])) == nil)
        #expect(shape.signer(of: ContractCall(contract: Self.factory, function: "upgrade", arguments: [])) == nil)
        #expect(shape.signer(of: ContractCall(contract: Self.account, function: "transfer", arguments: [])) == nil)
    }
}
