import Foundation
import stellarsdk

/// État d'une carte sur la chaîne (`CardState` du terminal).
struct CardState: Equatable, Sendable {
    /// Pocket déployée, ou `nil` si la carte n'a jamais été enregistrée.
    let pocket: String?
    /// Main account indiqué par la Pocket (`pocket.owner`), ou `nil` sans Pocket. Égal à `pocket` juste après l'enregistrement.
    let pocketOwner: String?
    /// Campagne `nfc-nft` qui connaît la carte, et numéro du NFT, ou `nil`.
    let nftContract: String?
    let tokenID: UInt32?
    /// Propriétaire du NFT (la Pocket), ou `nil`.
    let nftOwner: String?
}

/// Ce qu'une carte tapée se révèle être (`CardResolution` du terminal).
enum CardResolution: Equatable, Sendable {
    enum CandidateSource: String, Equatable, Sendable {
        /// Compte mémorisé sur le téléphone pour cette carte.
        case hint
        /// Compte indiqué par la Pocket (`pocket.owner`).
        case pocket
    }

    /// La carte est membre de ce Main account (`has_card` l'a confirmé).
    case signIn(account: String, source: CandidateSource)
    /// Pas de Pocket, rien ne la nomme : **carte non enregistrée**, refusée par le wallet.
    case newCard
    /// Enregistrée et à personne : sa Pocket pointe vers elle-même. Une carte neuve qui rencontre son premier propriétaire.
    case enrolled
    /// Tous les comptes qu'on a pu nommer ont refusé la carte (retirée d'un compte). `lastKnown` sert seulement au texte.
    case orphan(lastKnown: String?)
    /// Un compte dit avoir la carte, mais son code n'est pas celui d'un compte ChimpDAO : il pourrait garder ce qu'on y
    /// dépose. Refusé, jamais ouvert.
    case unrecognised(account: String)
    /// Au moins une question n'a pas pu être posée (réseau) : **re-taper**, ne jamais conclure « orphelin ».
    case unknown(detail: String)
}

/// Ce que les lectures ont établi (`Evidence` de `resolve.ts`).
struct CardEvidence: Equatable {
    struct Tried: Equatable {
        let account: String
        let source: CardResolution.CandidateSource
        let member: Bool
    }

    /// Comptes interrogés, dans l'ordre, avec la réponse de `has_card`.
    var tried: [Tried] = []
    /// Une recherche de candidat ou une vérification d'appartenance a échoué pour de bon (réseau).
    var failed = false
    /// Pocket de la carte, si elle existe. Une Pocket qui se possède elle-même est la marque de l'enregistrement.
    var ownPocket: String?
    /// Un compte qui dit avoir la carte, mais dont le code n'est pas celui d'un compte ChimpDAO.
    var unrecognised: String?

    /// `decideResolution` : toute la décision en une fonction pure, testable sans réseau.
    func decide() -> CardResolution {
        if let member = tried.first(where: \.member) {
            return .signIn(account: member.account, source: member.source)
        }
        // Quelqu'un a refusé mais un autre n'a pas pu être interrogé : « orphelin » est destructeur, on fait re-taper.
        if failed { return .unknown(detail: "Couldn't check this card") }
        if let unrecognised { return .unrecognised(account: unrecognised) }
        if let first = tried.first {
            if let ownPocket, first.account == ownPocket { return .enrolled }
            return .orphan(lastKnown: first.account)
        }
        // Rien ne nomme la carte et sa Pocket est absente : carte vierge.
        return .newCard
    }
}

/// Lit l'état d'une carte et décide ce qu'elle est. Implémenté par `ChainCardResolver` et `MockCardResolver`.
protocol CardResolving {
    /// `resolveAccountForCard` : `hint` = compte mémorisé sur le téléphone pour cette carte, vérifié en premier.
    func resolve(_ publicKey: ChipPublicKey, hint: String?) async throws -> CardResolution
    /// `readCardState` : tout ce dont l'onboarding a besoin, en une lecture.
    func state(of publicKey: ChipPublicKey) async throws -> CardState
}

/// Lectures sur la chaîne, en simulation (rien n'est signé ni payé). Source des simulations : le payeur de frais,
/// comme `simBuilderFor` du terminal.
struct ChainCardResolver: CardResolving {
    let config: ChimpNetworkConfig
    let client: SorobanClient

    init(config: ChimpNetworkConfig) {
        self.config = config
        client = SorobanClient(config: config)
    }

    private var factory: PocketFactoryClient { PocketFactoryClient(client: client, contract: config.contracts.factory) }
    private var nfcNft: NfcNftClient { NfcNftClient(client: client, defaultContract: config.contracts.nfcNft, collection: config.contracts.collection) }
    private var pocketClient: PocketClient { PocketClient(client: client) }
    private var accountClient: ChimpAccountClient { ChimpAccountClient(client: client, config: config) }

    /// Le code d'un compte ChimpDAO : une version que la flotte du factory a publiée (sa tête ou son historique : un
    /// compte resté sur une ancienne version reste le sien), ou la référence d'un Main `Managed` vers ce factory. Pas la
    /// tête seule (des comptes tournent sur l'historique), et pas d'acceptation sans tête publiée.
    static func isChimpAccount(_ executable: ContractExecutable, fleet: FleetTarget, factory: String) -> Bool {
        switch executable {
        case .wasm(let hash):
            let published = (fleet.head.map { [$0] } ?? []) + fleet.history
            return published.contains { ContractUpdates.normHash($0) == ContractUpdates.normHash(hash) }
        case .fleet(let owner, let tag):
            return owner == factory && tag == "account"
        case .asset:
            return false
        }
    }

    /// `nil` : pas pu le lire (réseau, contrat sans instance) ; jamais une raison de refuser, seulement de réessayer.
    /// Revue de sécurité S-2 : la réponse d'un compte (`has_card`, `passkeys`) ne vaut que si son code est celui de ChimpDAO.
    static func runsChimpAccountCode(_ account: String, client: SorobanClient, factory: String) async -> Bool? {
        do {
            let fleet = try await FleetClient.readFleet(ChainFleetReader(client))
            guard let executable = try await FleetClient.readExecutables([account], reader: SorobanLedgerEntryReader(client: client))[account] else {
                return nil
            }
            return isChimpAccount(executable, fleet: fleet.account, factory: factory)
        } catch {
            return nil
        }
    }

    func state(of publicKey: ChipPublicKey) async throws -> CardState {
        try await Self.readCardState(publicKey, source: try config.readAccount(),
                                     factory: factory, nfcNft: nfcNft, pocketClient: pocketClient)
    }

    /// `readCardState`. `token_id` qui « trappe » = carte jamais enregistrée (état normal d'une carte vierge) ;
    /// une panne réseau remonte, sinon une carte enregistrée passerait pour vierge.
    static func readCardState(
        _ publicKey: ChipPublicKey,
        source: Account,
        factory: PocketFactoryClient,
        nfcNft: NfcNftClient,
        pocketClient: PocketClient
    ) async throws -> CardState {
        let pocket = try await factory.pocket(of: publicKey, source: source)
        var pocketOwner: String?
        if let pocket {
            pocketOwner = try await pocketClient.owner(of: pocket, source: source)
        }
        var nftContract: String?
        var tokenID: UInt32?
        var nftOwner: String?
        do {
            let found = try await nfcNft.token(of: publicKey, source: source)
            nftContract = found.contract
            tokenID = found.tokenID
            nftOwner = try await nfcNft.owner(ofToken: found.tokenID, contract: found.contract, source: source)
        } catch let error as StellarError where error.isContractTrap {
            // Carte jamais enregistrée (ou NFT d'un ancien contrat sans propriétaire) : « on n'a pas pu l'apprendre ».
        }
        return CardState(pocket: pocket, pocketOwner: pocketOwner, nftContract: nftContract, tokenID: tokenID, nftOwner: nftOwner)
    }

    func resolve(_ publicKey: ChipPublicKey, hint: String?) async throws -> CardResolution {
        let source = try config.readAccount()
        var evidence = CardEvidence()
        var seen = Set<String>()

        func check(_ account: String, _ origin: CardResolution.CandidateSource) async -> Bool {
            guard seen.insert(account).inserted else { return false }
            do {
                let member = try await accountClient.hasCard(account: account, publicKey: publicKey, source: source)
                // Revue de sécurité S-2 : `has_card` est la réponse du compte lui-même ; seul un code ChimpDAO la rend vraie.
                if member {
                    switch await Self.runsChimpAccountCode(account, client: client, factory: config.contracts.factory) {
                    case true?: break
                    case false?:
                        evidence.unrecognised = account
                        return false
                    case nil:
                        evidence.failed = true
                        return false
                    }
                }
                evidence.tried.append(.init(account: account, source: origin, member: member))
            } catch let error as StellarError where error.isContractTrap {
                // Un « trap » est une RÉPONSE : ce n'est pas un Main account (souvent une Pocket qui pointe vers elle-même).
                evidence.tried.append(.init(account: account, source: origin, member: false))
            } catch {
                // Réseau, délai, nœud qui refuse : vraiment « pas demandé », jamais « orphelin ».
                evidence.failed = true
            }
            return evidence.tried.last?.member ?? false
        }

        if let hint, await check(hint, .hint) { return evidence.decide() }

        do {
            // La Pocket de la carte est le seul pointeur que la chaîne porte toujours : c'est le candidat qui fait foi.
            if let pocket = try await factory.pocket(of: publicKey, source: source) {
                evidence.ownPocket = pocket
                let owner = try await pocketClient.owner(of: pocket, source: source)
                if await check(owner, .pocket) { return evidence.decide() }
            }
        } catch {
            evidence.failed = true
        }
        return evidence.decide()
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Faux résolveur pour le simulateur : aucune requête réseau.
struct MockCardResolver: CardResolving {
    var resolution: CardResolution = .enrolled
    var delay: Duration = .milliseconds(600)

    func resolve(_ publicKey: ChipPublicKey, hint: String?) async throws -> CardResolution {
        try await Task.sleep(for: delay)
        return resolution
    }

    func state(of publicKey: ChipPublicKey) async throws -> CardState {
        try await Task.sleep(for: delay)
        let pocket = try PocketFactoryClient.predictedPocket(
            factory: ChimpNetworkConfig.testnet.contracts.factory, publicKey: publicKey, network: .testnet
        )
        return CardState(pocket: pocket, pocketOwner: pocket, nftContract: ChimpNetworkConfig.testnet.contracts.nfcNft, tokenID: 7, nftOwner: pocket)
    }
}
#endif
