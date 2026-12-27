import Foundation
import stellarsdk

/// Mettre à jour le code d'un contrat (« Updates », étape 2). Portage de `update-run.ts` (`performUpdate`,
/// `inspectUpdate`) et des routes de `provisioning.ts` (`updateAccountCode`, `accountHopCalls`, `upgradePurse`,
/// `accountVersion`, `accountFactory`, `checkUpdate`, `runUpdate`). Voir `CLIENT-INTEGRATION.md` §6.5 à §6.7.
///
/// Découpé pour l'iPhone comme les autres appels signés par une carte : **avant le tap** (lectures de la chaîne, choix de
/// la route, autorisation préparée), puis **après le tap** (envoi, puis relecture du contrat, quoi qu'il arrive).
///
/// Écarts avec le terminal :
/// - compte v2 sans factory (saut interrompu) : `set_factory` puis `update()` **en un seul lot du router**, une seule
///   signature (le terminal fait deux signatures ; deux taps d'affilée sur iPhone) ;
/// - compte v2 dont le factory enregistré n'est pas celui de `Config/` : refus, rien n'est signé (`update()` installerait
///   ce que ce factory-là désigne).

/// Les fonctions qu'une carte signe sur ses propres contrats (`cardLifecycleShape` de `card-auth.ts`) : la Pocket et le
/// Main account répondent **à eux-mêmes** (`require_auth` sur leur propre adresse), donc le signataire est le contrat
/// appelé. Réclamé par adresse **et** fonction : une forme qui réclamerait un appel qu'elle ne comprend pas ferait signer
/// autre chose. Rien n'est « pris » : chaque fonction est une feuille.
struct CardLifecycleShape: AuthShape {
    /// `require_chip` sur la Pocket.
    static let pocketMethods: Set<String> = ["set_owner", "upgrade", "set_upgrade_policy"]
    /// `require_self` sur le compte, 1 carte sur n.
    static let accountMethods: Set<String> = [
        "add_card", "remove_card", "add_passkey", "remove_passkey", "abandon", "upgrade", "update", "set_factory", "set_upgrade_policy",
    ]

    var pocket: String?
    let account: String?

    func signer(of call: ContractCall) -> String? {
        if let pocket, call.contract == pocket, Self.pocketMethods.contains(call.function) { return call.contract }
        if let account, call.contract == account, Self.accountMethods.contains(call.function) { return call.contract }
        return nil
    }

    func pulls(of call: ContractCall, from: String) throws -> [ContractCall] { [] }
}

/// Le contrat à mettre à jour et la version visée (`UpdateTarget`).
struct UpdateTarget: Equatable, Sendable {
    /// Le Main account (n'importe quelle carte ou passkey du compte signe), ou le wallet d'une carte `Manual` (seulement
    /// cette carte signe).
    let kind: ContractComponent
    let address: String
    /// La version à faire tourner, hexadécimal minuscule : la tête du code livré avec l'app, relue avant toute signature
    /// (`UpdateRun.preflight`). Pour un changement de politique, cette même tête, que le contrat fait déjà tourner : c'est
    /// la seule condition pour proposer le choix.
    let wasmHash: String
    /// Un changement de politique plutôt que de code (CLIENT-INTEGRATION §6.8) : `Managed` (`true`) ou `Manual` (`false`).
    /// `set_upgrade_policy` signé, puis `apply_upgrade_policy`, que n'importe qui peut appeler.
    var managed: Bool? = nil
}

/// L'issue d'une mise à jour (`UpdateOutcome`).
enum UpdateOutcome: Equatable, Sendable {
    /// La chaîne faisait déjà tourner la version visée : rien n'a été signé.
    case alreadyCurrent
    /// Le contrat fait tourner la version visée. Hash `nil` : arrivée malgré une erreur à l'envoi.
    case updated(transactionHash: String?)
}

enum UpdateError: Error, Equatable, LocalizedError {
    /// Le contrat suit la flotte : il n'a pas de code à lui à mettre à jour (`upgrade-managed`).
    case followsFleet
    /// Le code de la version n'est pas installé sur le réseau (`update-wasm-missing`).
    case wasmMissing(hash: String)
    /// Le compte demande à un autre factory que celui de ChimpDAO ce qu'il doit installer : rien n'est signé.
    case unexpectedFactory(found: String, expected: String)
    /// Relue juste avant la vérification, la mise à jour n'est plus proposée vers cette version (la chaîne a changé de
    /// tête depuis cette version de l'app, ou le contrat de code) : rien n'est signé.
    case notOffered
    /// Envoyée, mais le contrat ne fait pas encore tourner la version (`update-unverified`).
    case unverified(hash: String, transactionHash: String?)
    /// Le choix est enregistré, mais le code ne le suit pas encore : « Check again » finit sans signature.
    case policyUnverified(transactionHash: String?)
    /// Le wallet de la carte fait tourner la version, mais l'`apply_upgrade_policy` qu'il pouvait encore devoir n'est pas
    /// passé (§6.7) : « Check again » le refait, sans carte.
    case applyOwed(transactionHash: String?)

    var errorDescription: String? {
        switch self {
        case .followsFleet: "This follows ChimpDAO's code and updates by itself. Nothing to sign."
        case .wasmMissing: "The new version isn't on the network yet. Nothing was signed."
        case .unexpectedFactory: "This account takes its updates from an unknown source. For your safety, nothing was signed."
        case .notOffered: "This version of the app no longer offers this update. Update the app, or try again later. Nothing was signed."
        case .unverified: "The update was sent, but the account doesn't run the new version yet."
        case .policyUnverified: "Your choice was saved, but it hasn't taken effect yet."
        case .applyOwed: "Your card's wallet runs the new version, but one last step didn't go through. Check again to finish it, no card needed."
        }
    }
}

/// Ce dont la logique d'une mise à jour a besoin de la chaîne (`UpdateDeps`), derrière un protocole pour les tests.
protocol UpdateChainReading {
    /// Le code que le contrat fait tourner, lu **sur la chaîne**, jamais dans un cache.
    func executable(of address: String) async throws -> ContractExecutable
    func isInstalled(_ hash: String) async throws -> Bool
    /// La flotte du factory, lue sur la chaîne, jamais dans un cache.
    func fleet() async throws -> Fleet
}

/// La logique d'une mise à jour, chaque effet injecté (`update-run.ts`). L'état visé est « le hash du code = la cible » :
/// la refaire, ou la faire depuis un autre téléphone, ne change rien. L'ordre est tout le dessin :
/// 1. lire la chaîne ; 2. déjà là : s'arrêter, ne rien demander ; 3. refuser ce qui ne peut pas se faire ;
/// 4. signer et envoyer, puis **relire** quoi qu'il arrive.
enum UpdateRun {
    /// Pauses entre les relectures : un ledger fermé met un moment à être lisible.
    static let readbackDelay: Duration = .milliseconds(1500)
    static let readbackTries = 3
    static let ambiguousTries = 4

    enum Preflight: Equatable {
        case current
        case needed
    }

    static func runs(_ executable: ContractExecutable, _ hash: String) -> Bool {
        if case .wasm(let current) = executable { return ContractUpdates.normHash(current) == ContractUpdates.normHash(hash) }
        return false
    }

    /// Un Main au code qui prend des passkeys : il suit la flotte, ou fait tourner la tête livrée avec l'app ou celle que
    /// la chaîne nomme (une publication plus récente que l'app). Rien ne se signe sur ces hash.
    static func takesPasskeys(_ executable: ContractExecutable, published: PublishedCode, chain: FleetTarget) -> Bool {
        if case .fleet = executable { return true }
        return [published.head, chain.head].compactMap { $0 }.contains { runs(executable, $0) }
    }

    /// Avant le tap (`inspectUpdate` + les refus du début de `performUpdate`) : y a-t-il quelque chose à faire, et
    /// peut-on le faire ? Une Pocket qui suit la flotte, ou une version absente : refus, sans tap.
    ///
    /// Revue de sécurité H5-b : la cible vient de la dernière lecture de l'écran, peut-être ancienne. Le code du contrat
    /// et la flotte sont donc relus et jugés de nouveau contre le code livré (`published`) : la mise à jour doit toujours
    /// être proposée, et vers cette cible, sinon rien n'est signé.
    static func preflight(_ target: UpdateTarget, published: PublishedCode, chain: UpdateChainReading) async throws -> Preflight {
        let now = try await chain.executable(of: target.address)
        if runs(now, target.wasmHash) { return .current }
        if case .fleet = now { throw UpdateError.followsFleet }
        let status = ContractUpdates.status(published: published, chain: try await chain.fleet().target(target.kind), current: now)
        guard case .available(_, let to) = status, to == ContractUpdates.normHash(target.wasmHash) else {
            throw UpdateError.notOffered
        }
        guard try await chain.isInstalled(to) else { throw UpdateError.wasmMissing(hash: to) }
        return .needed
    }

    /// Le wallet d'une carte qui fait tourner la version peut encore devoir un `apply_upgrade_policy` (CLIENT-INTEGRATION
    /// §6.7) : sans lui, n'importe qui pourrait plus tard le figer sur une tête que sa carte n'a pas acceptée. `apply` le
    /// paie, sans carte ; refusé, la mise à jour reste faite et l'erreur le dit (« Check again » le refait).
    ///
    /// Il fige le wallet sur la tête que la chaîne nomme **maintenant** : payé seulement tant que c'est encore la version
    /// visée (revue de sécurité H5-b). Après une publication plus récente que l'app, l'app ferait elle-même ce qu'il évite.
    static func applyOwed(
        _ target: UpdateTarget, transactionHash: String?, chainHead: () async throws -> String?, apply: () async throws -> Void
    ) async throws {
        guard target.kind == .pocket, target.managed == nil else { return }
        do {
            guard try await chainHead().map(ContractUpdates.normHash) == ContractUpdates.normHash(target.wasmHash) else { return }
            try await apply()
        } catch let error as FeeAccountError {
            throw error // Sa phrase dit combien envoyer : sans ces XLM, « Check again » échouerait toujours.
        } catch {
            throw UpdateError.applyOwed(transactionHash: transactionHash)
        }
    }

    /// Une erreur qui ne dit pas si la transaction est arrivée (`isAmbiguous`) : le réseau ne l'a pas confirmée à temps,
    /// ou n'a pas répondu à l'envoi. Distincte d'un refus, après lequel une relecture est une formalité.
    static func isAmbiguous(_ error: Error) -> Bool {
        switch error {
        case StellarError.notConfirmed, StellarError.sendUnanswered: true
        default: false
        }
    }

    /// Après le tap : envoie, puis relit le contrat quoi qu'il arrive (fin de `performUpdate`). Une erreur ambiguë est
    /// relue plus longtemps ; un refus, une fois. Arrivée malgré l'erreur : réussite, sans hash.
    static func sendAndConfirm(
        _ target: UpdateTarget,
        chain: UpdateChainReading,
        send: () async throws -> String,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> UpdateOutcome {
        let wasmHash = ContractUpdates.normHash(target.wasmHash)
        var sent: String?
        var failure: Error?
        do {
            sent = try await send()
        } catch {
            failure = error
        }
        let tries = failure.map { isAmbiguous($0) ? ambiguousTries : 1 } ?? readbackTries
        for attempt in 0..<tries {
            if attempt > 0 { try await sleep(readbackDelay * attempt) }
            // Une lecture ratée n'est pas un verdict : on réessaie, puis on retombe sur l'erreur.
            if let after = try? await chain.executable(of: target.address), runs(after, wasmHash) {
                return .updated(transactionHash: sent)
            }
        }
        if let failure { throw failure }
        throw UpdateError.unverified(hash: wasmHash, transactionHash: sent)
    }
}

/// Ce qui est prêt avant le tap : la route choisie et l'autorisation que la carte signera.
struct PreparedUpdate {
    enum Route: Equatable {
        /// Compte v1 (code d'avant les passkeys) : `upgrade(hash)` puis `set_factory(factory)`, un lot du router.
        case accountHop
        /// Compte v2 sans factory (saut interrompu) : `set_factory(factory)` puis `update()`, un lot du router.
        case accountSetFactoryThenUpdate
        /// Compte v2 : `update()`, sans argument (il installe ce que son factory désigne).
        case accountUpdate
        /// Wallet d'une carte `Manual` : `upgrade(hash)`, signé par sa puce.
        case pocketUpgrade
        /// Main ou wallet : `set_upgrade_policy(policy)`, signé comme une mise à jour.
        case setPolicy(managed: Bool)
    }

    let target: UpdateTarget
    let route: Route
    /// L'adresse du factory dont le compte recevra ses mises à jour, **en entier** sur l'écran de vérification.
    let factory: String
    let call: PreparedIntegrationCall
}

/// Lectures et appels réels d'une mise à jour.
struct ContractUpdateClient: UpdateChainReading {
    let client: SorobanClient
    let config: ChimpNetworkConfig
    private let reader: any ContractReading

    init(client: SorobanClient, config: ChimpNetworkConfig, reader: (any ContractReading)? = nil) {
        self.client = client
        self.config = config
        self.reader = reader ?? SimulationReader(client: client)
    }

    private var ledger: SorobanLedgerEntryReader { SorobanLedgerEntryReader(client: client) }

    // MARK: Lectures

    func executable(of address: String) async throws -> ContractExecutable {
        guard let found = try await FleetClient.readExecutables([address], reader: ledger)[address] else {
            throw StellarError.invalidResponse("\(address.prefix(8))… has no contract instance")
        }
        return found
    }

    func isInstalled(_ hash: String) async throws -> Bool {
        try await FleetClient.isInstalled(hash, reader: ledger)
    }

    func fleet() async throws -> Fleet {
        try await FleetClient.readFleet(ChainFleetReader(client))
    }

    /// La génération du code du compte (`accountVersion`) : le code d'avant les passkeys n'a pas `version()`, et c'est
    /// ainsi qu'il se reconnaît (un refus du contrat se lit 1).
    func accountVersion(_ account: String) async throws -> UInt32 {
        do {
            let value = try await reader.readValue(contract: account, function: "version", arguments: [])
            guard case .u32(let version) = value else { throw StellarError.invalidResponse("version returned \(value)") }
            return version
        } catch {
            if (error as? StellarError)?.isContractTrap == true { return 1 }
            throw error
        }
    }

    /// Le factory que le compte interroge (`accountFactory`) ; `nil` s'il n'en a pas reçu, ou si son code est trop ancien.
    func accountFactory(_ account: String) async throws -> String? {
        do {
            let value = try await reader.readValue(contract: account, function: "factory", arguments: [])
            if case .void = value { return nil }
            guard let address = value.address else { throw StellarError.invalidResponse("factory returned \(value)") }
            return try address.toStrKey()
        } catch {
            if (error as? StellarError)?.isContractTrap == true { return nil }
            throw error
        }
    }

    /// `upgrade_policy()` : `true` pour `Managed`. `nil` : un code trop ancien pour en avoir une.
    func upgradePolicy(_ address: String) async throws -> Bool? {
        do {
            let value = try await reader.readValue(contract: address, function: "upgrade_policy", arguments: [])
            guard case .vec(let items?) = value, items.count == 1, case .symbol(let name) = items[0], ["Managed", "Manual"].contains(name) else {
                throw StellarError.invalidResponse("upgrade_policy returned \(value)")
            }
            return name == "Managed"
        } catch {
            if (error as? StellarError)?.isContractTrap == true { return nil }
            throw error
        }
    }

    // MARK: Politique de mise à jour

    /// `apply_upgrade_policy()`, sans signature : le code rejoint la politique enregistrée (CLIENT-INTEGRATION §6.7).
    /// `#405` (wallet) ou `#512` (compte) : rien n'était dû.
    /// Rien de dû se dit sans lire le compte de frais : un compte de frais illisible n'est jamais « une dernière étape ratée ».
    func applyUpgradePolicy(_ address: String, fee: FeeAccount) async throws {
        guard try await owesPolicyApply(address),
              let transaction = try await owedApply(address, source: try await client.source(paidBy: fee)) else { return }
        _ = try await client.refitAndSubmit(transaction, fee: fee)
    }

    /// Le contrat doit-il encore son `apply_upgrade_policy` ? Simulé, rien n'est envoyé. Toute autre erreur remonte :
    /// une lecture ratée ne dit pas « rien n'est dû ».
    func owesPolicyApply(_ address: String) async throws -> Bool {
        try await owedApply(address, source: try config.readAccount()) != nil
    }

    /// `apply_upgrade_policy()` simulé et assemblé ; `nil` si rien n'était dû (`#405`, `#512`).
    private func owedApply(_ address: String, source: Account) async throws -> Transaction? {
        let transaction = try client.contractCall(source: source, contract: address, function: "apply_upgrade_policy", arguments: [])
        do {
            try client.assemble(transaction, with: try await client.simulate(transaction))
        } catch StellarError.simulationFailed(let detail) where detail.contains("#405") || detail.contains("#512") {
            return nil
        }
        return transaction
    }

    /// Le code suit-il la politique enregistrée ? `Managed` : il pointe vers la flotte ; `Manual` : il a son propre wasm.
    private func follows(_ address: String, managed: Bool) async throws -> Bool {
        if case .fleet = try await executable(of: address) { return managed }
        return !managed
    }

    // MARK: Avant le tap

    /// Y a-t-il quelque chose à signer (`checkUpdate`) ? Lit la chaîne. Un compte qui fait déjà tourner la version mais n'a
    /// jamais reçu son factory (saut interrompu) a encore une signature à donner. Une politique déjà enregistrée n'en
    /// demande pas : si le code ne la suit pas encore, `apply_upgrade_policy` finit sans signature. Un wallet de carte à
    /// jour paie de même l'apply qu'il peut encore devoir (`UpdateRun.applyOwed`).
    func check(_ target: UpdateTarget, fee: FeeAccount) async throws -> UpdateRun.Preflight {
        if let managed = target.managed {
            _ = try await trustedFactory(target)
            guard try await upgradePolicy(target.address) == managed else { return .needed }
            if try await !follows(target.address, managed: managed) { try await applyUpgradePolicy(target.address, fee: fee) }
            return .current
        }
        let preflight = try await UpdateRun.preflight(target, published: config.contracts.code(target.kind), chain: self)
        if preflight == .current {
            try await UpdateRun.applyOwed(target, transactionHash: nil, chainHead: { try await fleet().pocket.head }) {
                try await applyUpgradePolicy(target.address, fee: fee)
            }
        }
        if preflight == .current, target.kind == .account, try await accountVersion(target.address) >= 2,
           try await accountFactory(target.address) == nil {
            return .needed
        }
        return preflight
    }

    /// Le factory du compte (`nil` : aucun, ou un wallet de carte), refusé s'il n'est pas celui de `Config/`. `update()`,
    /// un changement de politique et son apply installent le code que ce factory désigne, et un signataire retiré depuis a
    /// pu en laisser un autre.
    private func trustedFactory(_ target: UpdateTarget) async throws -> String? {
        guard target.kind == .account, let factory = try await accountFactory(target.address) else { return nil }
        guard factory == config.contracts.factory else {
            throw UpdateError.unexpectedFactory(found: factory, expected: config.contracts.factory)
        }
        return factory
    }

    /// La route, lue sur la chaîne et jamais retenue (`updateAccountCode`, `upgradePurse`).
    func route(for target: UpdateTarget) async throws -> PreparedUpdate.Route {
        let factory = try await trustedFactory(target)
        if let managed = target.managed { return .setPolicy(managed: managed) }
        switch target.kind {
        case .pocket:
            return .pocketUpgrade
        case .account:
            guard try await accountVersion(target.address) >= 2 else { return .accountHop }
            return factory == nil ? .accountSetFactoryThenUpdate : .accountUpdate
        }
    }

    /// Les appels de chaque route (`accountHopCalls`, `update`, `upgrade`), sans réseau : la racine signée et, pour un lot
    /// du router, ses jambes. Le factory est celui de `Config/`.
    static func calls(
        for route: PreparedUpdate.Route, target: UpdateTarget, factory: String, router: String
    ) throws -> (root: ContractCall, legs: [ContractCall]?) {
        if case .setPolicy(let managed) = route {
            return (ContractCall(contract: target.address, function: "set_upgrade_policy", arguments: [ChipAuthEncoding.upgradePolicy(managed: managed)]), nil)
        }
        guard let hash = Data(hex: ContractUpdates.normHash(target.wasmHash)), hash.count == 32 else {
            throw StellarError.invalidResponse("not a 32-byte wasm hash: \(target.wasmHash)")
        }
        let upgrade = ContractCall(contract: target.address, function: "upgrade", arguments: [.bytes(hash)])
        let setFactory = ContractCall(contract: target.address, function: "set_factory", arguments: [try ContractArgument.address(factory)])
        let update = ContractCall(contract: target.address, function: "update", arguments: [])
        switch route {
        case .pocketUpgrade, .accountUpdate, .setPolicy:
            return (route == .pocketUpgrade ? upgrade : update, nil)
        case .accountHop:
            let legs = [upgrade, setFactory]
            return (try RouterBatch.call(router: router, caller: target.address, legs: legs), legs)
        case .accountSetFactoryThenUpdate:
            let legs = [setFactory, update]
            return (try RouterBatch.call(router: router, caller: target.address, legs: legs), legs)
        }
    }

    /// Prépare la mise à jour, avant le tap : route lue sur la chaîne, autorisation préparée comme pour les intégrations
    /// (arbre déclaré ; Main account : ses cartes et passkeys approuvent ; Pocket : `pocketCard` approuve). À appeler après
    /// `check` (`.needed`).
    func prepare(_ target: UpdateTarget, pocketCard: ChipPublicKey?) async throws -> PreparedUpdate {
        let route = try await route(for: target)
        let factory = config.contracts.factory
        let (root, legs) = try Self.calls(for: route, target: target, factory: factory, router: config.contracts.router)
        let authorizer: CallAuthorizer = target.kind == .pocket ? .pocket(target.address) : .account(target.address)
        let shape = target.kind == .pocket
            ? CardLifecycleShape(pocket: target.address, account: nil)
            : CardLifecycleShape(pocket: nil, account: target.address)
        let call = try await IntegrationCallClient(client: client, config: config).prepare(
            call: root, legs: legs, authorizer: authorizer, shape: shape, pocketCard: pocketCard
        )
        return PreparedUpdate(target: target, route: route, factory: factory, call: call)
    }

    // MARK: Après le tap

    /// Envoie l'autorisation signée, puis relit le contrat jusqu'à ce qu'il fasse tourner la version (`runUpdate`). Une
    /// politique : `apply_upgrade_policy` aussitôt, puis relecture. Un wallet mis à jour : `apply_upgrade_policy` une fois
    /// (§6.7) ; un refus ne défait pas la mise à jour, déjà vérifiée, il est dit (`UpdateRun.applyOwed`).
    func send(
        _ prepared: PreparedUpdate,
        signed: Approval,
        fee: FeeAccount,
        onProgress: ((PaymentProgress) -> Void)? = nil
    ) async throws -> UpdateOutcome {
        let integration = IntegrationCallClient(client: client, config: config)
        let address = prepared.target.address
        if case .setPolicy(let managed) = prepared.route {
            let hash = try await integration.sendSigned(
                prepared.call, signed: signed, fee: fee, source: try await client.source(paidBy: fee), onProgress: onProgress
            )
            try await applyUpgradePolicy(address, fee: fee)
            guard try await upgradePolicy(address) == managed, try await follows(address, managed: managed) else {
                throw UpdateError.policyUnverified(transactionHash: hash)
            }
            return .updated(transactionHash: hash)
        }
        let outcome = try await UpdateRun.sendAndConfirm(prepared.target, chain: self) {
            try await integration.sendSigned(
                prepared.call, signed: signed, fee: fee, source: try await client.source(paidBy: fee), onProgress: onProgress
            )
        }
        let hash: String? = if case .updated(let hash) = outcome { hash } else { nil }
        // Le factory n'est pas lu dans le code : une route qui l'enregistre est vérifiée par relecture, elle aussi.
        if prepared.target.kind == .account, prepared.route != .accountUpdate,
           try await accountFactory(prepared.target.address) != config.contracts.factory {
            throw UpdateError.unverified(hash: ContractUpdates.normHash(prepared.target.wasmHash), transactionHash: hash)
        }
        try await UpdateRun.applyOwed(prepared.target, transactionHash: hash, chainHead: { try await fleet().pocket.head }) {
            try await applyUpgradePolicy(address, fee: fee)
        }
        return outcome
    }
}
