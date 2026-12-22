import CoreNFC
import Foundation

/// Ce dont les mises à jour du code ont besoin sur la chaîne. `ChainUpdatesService` (testnet,
/// `FleetClient` et `ContractUpdateClient` de `Core/`) dans l'app ; `MockUpdatesService` pour le simulateur et les tests.
protocol UpdatesService {
    /// La flotte du factory et le code que font tourner ces contrats (un seul `getLedgerEntries`).
    func read(addresses: [String]) async throws -> (fleet: Fleet, executables: [String: ContractExecutable])
    /// Relu sur la chaîne juste avant la vérification : déjà à jour (rien à signer), ou à faire. Une politique déjà
    /// enregistrée que le code ne suit pas encore est finie ici, sans signature.
    func check(_ target: UpdateTarget) async throws -> UpdateRun.Preflight
    /// Le contrat doit-il encore son `apply_upgrade_policy` (CLIENT-INTEGRATION §6.7) ? Simulé, rien n'est envoyé ;
    /// `check` le paie.
    func owesPolicyApply(_ address: String) async throws -> Bool
    /// Route lue sur la chaîne et autorisation préparée, avant le tap.
    func prepare(_ target: UpdateTarget, pocketCard: ChipPublicKey?) async throws -> PreparedUpdate
    /// L'autorisation préparée expire-t-elle bientôt ? Alors on la prépare de nouveau avant le tap.
    func needsRefresh(_ prepared: PreparedUpdate) async throws -> Bool
    /// Envoi, puis relecture du contrat.
    func send(_ prepared: PreparedUpdate, signed: Approval) async throws -> UpdateOutcome
}

/// Branché sur `Core/` : lectures et simulations sur le réseau de la session, envoi **uniquement** par le compte de frais.
struct ChainUpdatesService: UpdatesService {
    let config: ChimpNetworkConfig
    let payer: FeePayer
    /// Le Main dont le compte de frais paie (celui ouvert sur le téléphone).
    let main: String?

    init(config: ChimpNetworkConfig, main: String?, payer: FeePayer? = nil) {
        self.config = config
        self.main = main
        self.payer = payer ?? FeeAccounts.live(config).payer
    }

    private var client: SorobanClient { SorobanClient(config: config) }
    private var updates: ContractUpdateClient { ContractUpdateClient(client: client, config: config) }

    func read(addresses: [String]) async throws -> (fleet: Fleet, executables: [String: ContractExecutable]) {
        let client = client
        async let fleet = FleetClient.readFleet(ChainFleetReader(client, cache: .shared))
        async let executables = FleetClient.readExecutables(addresses, reader: SorobanLedgerEntryReader(client: client))
        return try await (fleet, executables)
    }

    func check(_ target: UpdateTarget) async throws -> UpdateRun.Preflight {
        try await updates.check(target, fee: try await fee())
    }

    func owesPolicyApply(_ address: String) async throws -> Bool {
        try await updates.owesPolicyApply(address)
    }

    /// Avant le tap : le compte de frais peut payer l'envoi.
    func prepare(_ target: UpdateTarget, pocketCard: ChipPublicKey?) async throws -> PreparedUpdate {
        try await client.checkCanPay(try await fee())
        return try await updates.prepare(target, pocketCard: pocketCard)
    }

    func needsRefresh(_ prepared: PreparedUpdate) async throws -> Bool {
        SorobanAuth.needsRefresh(expirationLedger: prepared.call.expirationLedger, currentLedger: try await client.latestLedger())
    }

    func send(_ prepared: PreparedUpdate, signed: Approval) async throws -> UpdateOutcome {
        try await updates.send(prepared, signed: signed, fee: try await fee())
    }

    @MainActor
    private func fee() async throws -> FeeAccount {
        try await FeeAccounts.account(of: main, payer)
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Fausse chaîne : le compte et les wallets « changent de code » comme sur la chaîne, rien ne part. Réglable pour chaque
/// cas d'erreur.
final class MockUpdatesService: UpdatesService {
    enum Scenario: String, CaseIterable, Identifiable {
        /// Le Main account a une mise à jour, tout passe.
        case accountUpdate
        /// Tout est à jour.
        case upToDate
        /// Le Main account et une carte `Manual` ont une mise à jour.
        case accountAndCard
        /// Stellar injoignable pendant la lecture.
        case networkWhileReading
        /// Déjà fait depuis un autre téléphone : rien à signer.
        case alreadyDone
        /// Le code de la nouvelle version n'est pas sur le réseau.
        case wasmMissing
        /// Envoyée, mais le compte ne fait pas encore tourner la version.
        case notConfirmedYet

        var id: String { rawValue }
    }

    /// Le code publié du testnet, celui que l'app livre : la fausse chaîne le publie, et chaque contrat en fait tourner
    /// la première version ou la tête.
    static func oldHash(_ kind: ContractComponent) -> String { ChimpNetworkConfig.testnet.contracts.code(kind).history[0] }
    static func headHash(_ kind: ContractComponent) -> String { ChimpNetworkConfig.testnet.contracts.code(kind).head }
    static let fleetFactory = "CDWPHF7DRJ37GLFZGQDSO6RTX4QR75WTNKJUMFJRETQLIOAHFBU6RGYR"

    let scenario: Scenario
    let delay: Duration
    /// Code de chaque contrat, comme sur la chaîne.
    private(set) var code: [String: ContractExecutable] = [:]
    /// Wallets de cartes `Manual` (les autres suivent la flotte).
    private let manualPockets: Set<String>
    /// Qui approuve pour le Main account, comme `cards()` et `passkeys()` sur la chaîne.
    private let mainApprovers: Approvers
    private(set) var sendCount = 0
    /// Wallets à jour qui doivent encore leur `apply_upgrade_policy`.
    var owedApplies: Set<String> = []
    /// L'apply dû échoue (réseau, compte de frais).
    var failsApply = false
    /// ChimpDAO a publié un code plus récent que l'app : la tête que la chaîne nomme désormais.
    var newerHead: String?
    /// L'autorisation préparée a expiré pendant que le PIN ou le tap attendait.
    var preparedHasExpired = false

    init(
        scenario: Scenario = .accountUpdate, manualPockets: Set<String> = [],
        mainApprovers: Approvers = Approvers(cards: [MockChipReader.secp256k1Key, MockChipReader.p256Key]),
        delay: Duration = .milliseconds(500)
    ) {
        self.scenario = scenario
        self.delay = delay
        self.manualPockets = manualPockets
        self.mainApprovers = mainApprovers
    }

    private var fleet: Fleet {
        let published = ChimpNetworkConfig.testnet.contracts
        return Fleet(
            epoch: 9,
            pocket: FleetTarget(head: newerHead ?? published.pocketCode.head, history: published.pocketCode.history),
            account: FleetTarget(head: newerHead ?? published.accountCode.head, history: published.accountCode.history)
        )
    }

    private func current(_ address: String) -> ContractExecutable {
        if let known = code[address] { return known }
        if address.hasPrefix("C"), manualPockets.contains(address) {
            return .wasm(hash: scenario == .accountAndCard ? Self.oldHash(.pocket) : Self.headHash(.pocket))
        }
        return .wasm(hash: scenario == .upToDate ? Self.headHash(.account) : Self.oldHash(.account))
    }

    func read(addresses: [String]) async throws -> (fleet: Fleet, executables: [String: ContractExecutable]) {
        try await Task.sleep(for: delay)
        if scenario == .networkWhileReading { throw StellarError.rpc("The request timed out.") }
        var out: [String: ContractExecutable] = [:]
        for address in addresses {
            // Les wallets des cartes enregistrées par l'app suivent la flotte, sauf ceux déclarés `Manual`.
            let found = code[address] ?? (manualPockets.contains(address) || addresses.first == address
                ? current(address) : .fleet(owner: Self.fleetFactory, tag: "pocket"))
            code[address] = found
            out[address] = found
        }
        return (fleet, out)
    }

    func check(_ target: UpdateTarget) async throws -> UpdateRun.Preflight {
        try await Task.sleep(for: delay)
        if let managed = target.managed {
            // Une politique se lit dans le code, comme sur la chaîne une fois appliquée : `Managed` suit la flotte.
            if case .fleet = code[target.address] { return managed ? .current : .needed }
            return managed ? .needed : .current
        }
        switch scenario {
        case .alreadyDone:
            code[target.address] = .wasm(hash: Self.headHash(target.kind))
            return .current
        case .wasmMissing:
            throw UpdateError.wasmMissing(hash: target.wasmHash)
        default:
            guard UpdateRun.runs(current(target.address), target.wasmHash) else {
                if newerHead != nil { throw UpdateError.notOffered }
                return .needed
            }
            try await UpdateRun.applyOwed(target, transactionHash: nil, chainHead: { fleet.pocket.head }) {
                if failsApply { throw StellarError.rpc("The request timed out.") }
                owedApplies.remove(target.address)
            }
            return .current
        }
    }

    func owesPolicyApply(_ address: String) async throws -> Bool {
        try await Task.sleep(for: delay)
        return owedApplies.contains(address)
    }

    func prepare(_ target: UpdateTarget, pocketCard: ChipPublicKey?) async throws -> PreparedUpdate {
        try await Task.sleep(for: delay)
        let route: PreparedUpdate.Route = target.managed.map { .setPolicy(managed: $0) } ?? (target.kind == .pocket ? .pocketUpgrade : .accountHop)
        let (root, legs) = try ContractUpdateClient.calls(
            for: route, target: target, factory: Self.fleetFactory, router: ChimpNetworkConfig.testnet.contracts.router
        )
        let authorizer: CallAuthorizer = target.kind == .pocket ? .pocket(target.address) : .account(target.address)
        let invocation = try IntegrationCallClient.declaredInvocation(
            call: root, legs: legs, authorizer: authorizer,
            shape: CardLifecycleShape(pocket: target.kind == .pocket ? target.address : nil, account: target.kind == .account ? target.address : nil)
        )
        let declared = try DeclaredAuthorization(
            authorizer: target.address, invocation: invocation, passphrase: ChimpNetworkConfig.testnet.passphrase,
            expirationLedger: 1_000 + SorobanAuth.expirationLedgers, nonce: 7
        )
        let call = PreparedIntegrationCall(
            authorizer: authorizer, call: root, declared: declared, approvers: pocketCard.map { Approvers(cards: [$0]) } ?? mainApprovers
        )
        return PreparedUpdate(target: target, route: route, factory: Self.fleetFactory, call: call)
    }

    func needsRefresh(_ prepared: PreparedUpdate) async throws -> Bool { preparedHasExpired }

    func send(_ prepared: PreparedUpdate, signed: Approval) async throws -> UpdateOutcome {
        try await Task.sleep(for: delay)
        sendCount += 1
        if case .card(let tapped) = signed, !prepared.call.approvers.cards.contains(tapped.card.publicKey) {
            throw ChipError.cardNotAccepted(tapped: tapped.card.publicKey)
        }
        if scenario == .notConfirmedYet {
            throw UpdateError.unverified(hash: prepared.target.wasmHash, transactionHash: String(repeating: "e", count: 64))
        }
        code[prepared.target.address] = prepared.target.managed == true
            ? .fleet(owner: Self.fleetFactory, tag: prepared.target.kind == .pocket ? "pocket" : "account")
            : .wasm(hash: Self.headHash(prepared.target.kind))
        return .updated(transactionHash: String(repeating: "e", count: 64))
    }
}
#endif

extension UpdatesModel {
    /// Le service de l'app : la chaîne de la session. Sur un appareil sans NFC (simulateur), les builds Debug et Admin
    /// prennent la fausse chaîne (rien ne part), comme le retrait d'une carte.
    static func liveService(_ config: ChimpNetworkConfig, main: String?) -> UpdatesService {
        #if DESIGN_CATALOG
        if !NFCTagReaderSession.readingAvailable { return MockUpdatesService() }
        #endif
        return ChainUpdatesService(config: config, main: main)
    }
}
