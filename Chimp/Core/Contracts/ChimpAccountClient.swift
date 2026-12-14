import CryptoKit
import Foundation
import stellarsdk

/// Contrat `account` : le Main account, partagé par toutes les cartes du compte (ARCHITECTURE §2.3 et §3.5).
/// Portage de `ensureAccount` / `deployAccount` et de `hasCard` (`reference/terminal/src/chain/provisioning.ts`).
///
/// L'adresse est déterministe : déployeur = **payeur de frais** (compte G), sel = `sha256(clé publique)`.
/// Le déploiement ne demande aucune signature de la puce : la carte fondatrice est passée au constructeur.
struct ChimpAccountClient {
    let client: SorobanClient
    let config: ChimpNetworkConfig

    /// Sel du Main account d'une carte fondatrice (`ensureAccount` : `hash(pubBytesFromHex(publicKey))`).
    static func salt(for publicKey: ChipPublicKey) -> Data {
        Data(SHA256.hash(data: publicKey.bytes))
    }

    /// Sel d'une carte orpheline qui repart sur un nouveau compte (`recoverySalt` du terminal) :
    /// `sha256("chimp.recover.v1" ‖ clé publique ‖ 32 octets de l'ancien compte)`. Fixé par le couple (carte, ancien
    /// compte) : refaire la même reprise retombe sur le même compte, au lieu d'en déployer un second.
    static func recoverySalt(publicKey: ChipPublicKey, escapedFrom: String) throws -> Data {
        guard case .contract(let id) = try SCAddressXDR(contractId: escapedFrom) else {
            throw StellarError.invalidResponse("not a contract address: \(escapedFrom)")
        }
        return Data(SHA256.hash(data: Data("chimp.recover.v1".utf8) + publicKey.bytes + id.wrapped))
    }

    /// Adresse prévue : `HashIdPreimageContractId{ networkId, fromAddress{ payeur de frais, sel } }`.
    static func predictedAddress(feePayer: String, salt: Data, network: Network) throws -> String {
        try ContractIdUtils.deriveContractId(deployer: try SCAddressXDR(accountId: feePayer), salt: salt, network: network)
    }

    /// Adresse prévue du Main account fondé par cette carte (sel = `sha256(clé)`).
    static func predictedAddress(feePayer: String, publicKey: ChipPublicKey, network: Network) throws -> String {
        try predictedAddress(feePayer: feePayer, salt: salt(for: publicKey), network: network)
    }

    /// `createCustomContract{ wasmHash, address = payeur de frais, salt, constructorArgs = [Vec[CardSigner{curve, key}]] }` :
    /// `__constructor(cards: Vec<CardSigner>)` reçoit la carte fondatrice, et rien d'autre.
    static func deployOperation(wasmHash: String, feePayer: String, publicKey: ChipPublicKey, curve: ChipCurve, salt: Data? = nil) throws -> InvokeHostFunctionOperation {
        try InvokeHostFunctionOperation.forCreatingContractWithConstructor(
            wasmId: wasmHash,
            address: try SCAddressXDR(accountId: feePayer),
            constructorArguments: [.vec([ChipAuthEncoding.cardSigner(publicKey: publicKey, curve: curve)])],
            salt: WrappedData32(salt ?? Self.salt(for: publicKey))
        )
    }

    /// Arguments du constructeur à **trois** arguments du code actuel du compte :
    /// `__constructor(cards: Vec<CardSigner>, passkeys: Vec<PasskeySigner>, factory: Address)`
    /// (CLIENT-INTEGRATION §5.8). Un compte né d'une passkey n'a aucune carte, un compte né d'une carte
    /// aucune passkey : l'autre ensemble est vide.
    ///
    /// Le contrat exige au moins un signataire en tout, aucune clé ni aucun `credential_id` en double,
    /// au plus 16 cartes et **3** passkeys. On refuse ici, avant d'envoyer quoi que ce soit, pour que
    /// l'erreur ait une raison au lieu d'être un `#505`, `#508` ou `#509` payé en frais.
    static func constructorArguments(card: ChipKeyInfo? = nil, passkeys: [PasskeySigner], factory: String) throws -> [SCValXDR] {
        guard card != nil || !passkeys.isEmpty else {
            throw PasskeyError.invalid("an account needs at least one signer")
        }
        guard passkeys.count <= PasskeyWebAuthn.maxPasskeys else {
            throw PasskeyError.invalid("an account holds at most \(PasskeyWebAuthn.maxPasskeys) passkeys, got \(passkeys.count)")
        }
        guard Set(passkeys.map(\.publicKey)).count == passkeys.count else {
            throw PasskeyError.invalid("the same passkey key is listed twice")
        }
        guard Set(passkeys.map(\.credentialID)).count == passkeys.count else {
            throw PasskeyError.invalid("the same credential id is listed twice")
        }
        guard factory.hasPrefix("C") else {
            throw PasskeyError.invalid("the factory must be a contract address")
        }
        return [
            .vec(card.map { [ChipAuthEncoding.cardSigner(publicKey: $0.publicKey, curve: $0.curve)] } ?? []),
            .vec(try passkeys.map { try ChipAuthEncoding.passkeySigner($0) }),
            .address(try SCAddressXDR(contractId: factory)),
        ]
    }

    /// Naissance sur le constructeur à trois arguments : un compte sans carte (sel **tiré au hasard**, il
    /// n'y a pas de clé de puce d'où le dériver, donc à garder dans la note de reprise avant d'envoyer), ou
    /// un compte né d'une carte quand la flotte publie la tête du compte (sel de la carte).
    ///
    /// L'ancienne ``deployOperation(wasmHash:feePayer:publicKey:curve:salt:)`` reste pour un réseau dont la
    /// flotte ne publie pas de tête (le mainnet aujourd'hui) : le code livré n'y prend qu'un argument.
    static func deployOperation(wasmHash: String, feePayer: String, card: ChipKeyInfo? = nil, passkeys: [PasskeySigner], factory: String, salt: Data) throws -> InvokeHostFunctionOperation {
        guard salt.count == 32 else {
            throw PasskeyError.invalid("salt must be 32 bytes, got \(salt.count)")
        }
        return try InvokeHostFunctionOperation.forCreatingContractWithConstructor(
            wasmId: wasmHash,
            address: try SCAddressXDR(accountId: feePayer),
            constructorArguments: try constructorArguments(card: card, passkeys: passkeys, factory: factory),
            salt: WrappedData32(salt)
        )
    }

    func predictedAddress(for publicKey: ChipPublicKey) throws -> String {
        try Self.predictedAddress(feePayer: config.feePayer, publicKey: publicKey, network: client.network)
    }

    func predictedAddress(salt: Data) throws -> String {
        try Self.predictedAddress(feePayer: config.feePayer, salt: salt, network: client.network)
    }

    /// Transaction de déploiement, source = payeur de frais (séquence fraîche). `salt` : `nil` = sel de la carte fondatrice.
    ///
    /// Le compte naît sur la **tête publiée par la flotte**, comme un compte à passkey, pour pouvoir recevoir une
    /// passkey sans mise à jour d'abord (Pamphile, 2026-12-11). Sans tête publiée, sur le code livré avec l'app. Le sel,
    /// donc l'adresse, ne dépend pas du code : une reprise retrouve le même compte.
    func deployTransaction(for card: ChipKeyInfo, salt: Data? = nil) async throws -> Transaction {
        let source = try await client.account(config.feePayer)
        let fleet = try await FleetClient.readFleet(
            ChainFleetReader(reader: SimulationReader(client: client, source: config.feePayer), factory: config.contracts.factory),
            bundledAccount: config.contracts.accountWasmHash
        )
        let operation: InvokeHostFunctionOperation
        if PasskeyAvailability.canCreate(fleet: fleet) {
            let head = try PasskeyAccountBirth.birthWasmHash(fleet: fleet)
            try PasskeyAccountBirth.checkWasmRecognised(fleet: fleet, hash: head)
            operation = try Self.deployOperation(
                wasmHash: head, feePayer: config.feePayer, card: card, passkeys: [], factory: config.contracts.factory,
                salt: salt ?? Self.salt(for: card.publicKey)
            )
        } else {
            operation = try Self.deployOperation(
                wasmHash: config.contracts.accountWasmHash, feePayer: config.feePayer, publicKey: card.publicKey, curve: card.curve, salt: salt
            )
        }
        return try client.singleOperation(source: source, operation: operation)
    }

    /// Répétition à blanc : simule le déploiement sans rien envoyer. Renvoie les frais qui seraient payés (stroops).
    func simulateDeployment(for card: ChipKeyInfo, salt: Data? = nil) async throws -> UInt32 {
        let transaction = try await deployTransaction(for: card, salt: salt)
        try client.assemble(transaction, with: try await client.simulate(transaction))
        return transaction.fee
    }

    /// `ensureAccount` / `createFreshAccount` : réutilise le Main account s'il est déjà déployé, sinon le déploie (frais
    /// signés par le serveur de frais). Renvoie son adresse et le hash de la transaction (`nil` si rien n'a été envoyé).
    func ensureAccount(for card: ChipKeyInfo, salt: Data? = nil, feeSigner: FeeSigner) async throws -> (address: String, transactionHash: String?) {
        let address = try predictedAddress(salt: salt ?? Self.salt(for: card.publicKey))
        if try await client.isDeployed(address) { return (address, nil) }
        let hash = try await client.prepareAndSubmit(try await deployTransaction(for: card, salt: salt), feeSigner: feeSigner)
        return (address, hash)
    }

    /// Transaction de naissance d'un compte **sans carte** : source = payeur de frais, sel tiré au hasard
    /// (il n'y a pas de clé de puce d'où le dériver, donc il est gardé dans la note de reprise).
    /// `wasmHash` est la **tête du compte publiée par la flotte**, pas le hash livré avec l'app : le
    /// hash livré est le tout premier wasm du compte, dont le constructeur ne prend qu'un argument
    /// (`cards`). L'appeler avec trois arguments le fait « trapper » dès la simulation.
    func deployTransaction(passkeys: [PasskeySigner], salt: Data, wasmHash: String) async throws -> Transaction {
        let source = try await client.account(config.feePayer)
        let operation = try Self.deployOperation(
            wasmHash: wasmHash,
            feePayer: config.feePayer,
            passkeys: passkeys,
            factory: config.contracts.factory,
            salt: salt
        )
        return try client.singleOperation(source: source, operation: operation)
    }

    /// `ensureAccount` du chemin passkey : **idempotent sur le sel**. Si l'adresse que ce sel prédit est
    /// déjà déployée, on ne redéploie pas — c'est ce qui rend une création reprenable après une coupure.
    func ensureAccount(passkeys: [PasskeySigner], salt: Data, wasmHash: String, feeSigner: FeeSigner) async throws -> (address: String, transactionHash: String?) {
        let address = try predictedAddress(salt: salt)
        if try await client.isDeployed(address) { return (address, nil) }
        let hash = try await client.prepareAndSubmit(
            try await deployTransaction(passkeys: passkeys, salt: salt, wasmHash: wasmHash), feeSigner: feeSigner
        )
        return (address, hash)
    }

    /// `has_passkey(clé)` : le pendant de ``hasCard(account:publicKey:source:)``. Une simulation sans
    /// valeur n'est pas `false` : elle lève, pour que l'appelant distingue « non » de « pas de réponse ».
    func hasPasskey(account: String, key: Data, source: Account) async throws -> Bool {
        let value = try await client.readValue(source: source, contract: account, function: "has_passkey", arguments: [.bytes(key)])
        guard let member = value.bool else { throw StellarError.invalidResponse("has_passkey returned \(value)") }
        return member
    }

    /// `has_card(clé)` : un booléen. Une simulation sans valeur n'est pas `false` : elle lève une erreur, pour que
    /// l'appelant distingue « non » de « pas de réponse ». Sur une adresse qui n'est pas un compte, le contrat « trappe ».
    func hasCard(account: String, publicKey: ChipPublicKey, source: Account) async throws -> Bool {
        let value = try await client.readValue(source: source, contract: account, function: "has_card", arguments: [.bytes(publicKey.bytes)])
        guard let member = value.bool else { throw StellarError.invalidResponse("has_card returned \(value)") }
        return member
    }

    /// `cards()` : toutes les cartes du compte (`readAccountCards` de `provisioning.ts`), dans l'ordre du contrat.
    func cards(account: String, source: Account) async throws -> [(publicKey: ChipPublicKey, curve: ChipCurve)] {
        try Self.decodeCards(try await client.readValue(source: source, contract: account, function: "cards"))
    }

    /// `passkeys()` : les passkeys que le compte liste. C'est **la** source de vérité pour une
    /// connexion (§5.9) ; rien de local ne fait foi.
    ///
    /// Un compte encore sur le code d'avant les passkeys n'a pas de `passkeys()` : la simulation
    /// « trappe », et c'est la chaîne qui répond « aucune » (terminal `accountPasskeys`). Une panne
    /// du transport n'est pas une réponse et remonte : une lecture ratée ne passe jamais pour une
    /// liste vide.
    func passkeys(account: String, source: Account) async throws -> [PasskeySigner] {
        do {
            return try Self.decodePasskeys(try await client.readValue(source: source, contract: account, function: "passkeys"))
        } catch StellarError.simulationFailed {
            return []
        }
    }

    /// Qui peut approuver pour le Main : ses cartes et celles de ses passkeys que cette app peut faire signer, lues
    /// ensemble. La seule lecture de « qui signe » ; rien de local ne fait foi.
    func approvers(account: String, source: Account) async throws -> Approvers {
        async let cards = self.cards(account: account, source: try PocketClient.copy(source))
        async let passkeys = self.passkeys(account: account, source: try PocketClient.copy(source))
        return Approvers(cards: try await cards.map(\.publicKey), passkeys: PasskeyMainSigning.usable(try await passkeys))
    }

    /// `Vec<PasskeySigner { credential_id, key, rp_id_hash }>`. Une forme inattendue est une erreur,
    /// jamais une liste raccourcie : une passkey qu'on n'aurait pas su lire ferait refuser à tort une
    /// connexion légitime.
    static func decodePasskeys(_ value: SCValXDR) throws -> [PasskeySigner] {
        guard case .vec(let items) = value else { throw StellarError.invalidResponse("passkeys returned \(value)") }
        return try (items ?? []).map { item in
            guard case .map(let entries) = item else { throw StellarError.invalidResponse("Malformed passkey \(item)") }
            func bytes(_ name: String) throws -> Data {
                let field = entries?.first { if case .symbol(name) = $0.key { true } else { false } }?.val
                guard case .bytes(let data) = field else {
                    throw StellarError.invalidResponse("Malformed passkey: no \(name) in \(item)")
                }
                return data
            }
            return PasskeySigner(
                publicKey: try bytes("key"),
                credentialID: try bytes("credential_id"),
                relyingPartyIDHash: try bytes("rp_id_hash")
            )
        }
    }

    /// `Vec<CardSigner { curve, key }>` → cartes. Une forme inattendue ou une courbe inconnue est une erreur,
    /// jamais une liste raccourcie (`Malformed card`, `Unknown curve on account card`).
    static func decodeCards(_ value: SCValXDR) throws -> [(publicKey: ChipPublicKey, curve: ChipCurve)] {
        guard case .vec(let items) = value else { throw StellarError.invalidResponse("cards returned \(value)") }
        return try (items ?? []).map { item in
            guard case .map(let entries) = item else { throw StellarError.invalidResponse("Malformed card \(item)") }
            func field(_ name: String) -> SCValXDR? {
                entries?.first { if case .symbol(name) = $0.key { true } else { false } }?.val
            }
            guard case .bytes(let key) = field("key") else { throw StellarError.invalidResponse("Malformed card \(item)") }
            // `chipCurveOf` : le nom est le premier élément du `Vec` (variante d'enum sans donnée).
            let name: String? = switch field("curve") {
            case .vec(let parts): parts?.first.flatMap { if case .symbol(let s) = $0 { s } else { nil } }
            case .symbol(let s): s
            default: nil
            }
            let curve: ChipCurve
            switch name {
            case "Secp256r1": curve = .p256
            case "Secp256k1": curve = .secp256k1
            default: throw StellarError.invalidResponse("Unknown curve on account card: \(name ?? "nil")")
            }
            do {
                return (try ChipPublicKey(key), curve)
            } catch {
                throw StellarError.invalidResponse("Malformed card key (\(key.count) bytes)")
            }
        }
    }
}
