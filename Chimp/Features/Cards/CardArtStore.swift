import Observation
import stellarsdk
import SwiftUI

/// Le dessin imprimé d'une carte, prêt à afficher.
struct CardArt: Equatable, Sendable {
    let image: UIImage
    /// « Hamac » : le nom du dessin, pour VoiceOver.
    let design: String?
    /// La couleur qui domine sur les bords du dessin : le fond de la carte, repris par le bandeau de sa page.
    /// `nil` si elle n'a pas pu être relevée — le bandeau garde alors la couleur choisie pour la carte.
    var background: Color?

    /// Le nom du dessin, proposé comme nom de la carte tant que le champ est vide, s'il y tient.
    var suggestedCardName: String? {
        design.flatMap { $0.count <= AccountSetupModel.maximumCardNameLength ? $0 : nil }
    }
}

/// D'où viennent les dessins : la chaîne et Filebase dans l'app, un faux dans le catalogue et les tests.
protocol CardArtReading: Sendable {
    /// Le dessin de cette carte, ou `nil` si elle n'en a pas d'utilisable (pas de NFT, pas d'image, ou une image qui
    /// n'a pas les proportions d'une carte). Une panne réseau remonte.
    func art(forCard publicKey: ChipPublicKey) async throws -> CardArt?
}

/// La chaîne (quelle campagne, quel jeton, quelle adresse de métadonnées) puis Filebase (métadonnées, image).
struct ChainCardArtReader: CardArtReading {
    let config: ChimpNetworkConfig
    var fetcher: CardArtFetching = FilebaseFetcher()

    func art(forCard publicKey: ChipPublicKey) async throws -> CardArt? {
        let client = SorobanClient(config: config)
        let source = try config.readAccount()
        let nfcNft = NfcNftClient(client: client, defaultContract: config.contracts.nfcNft, collection: config.contracts.collection)
        // La campagne de la carte, pas celle de `Config/` : une carte OG et une carte de campagne ne sont pas au même endroit.
        let token = try await nfcNft.token(of: publicKey, source: source)
        let uri = try await nfcNft.tokenURI(tokenID: token.tokenID, contract: token.contract, source: source)
        guard let metadataURL = CardArtGateway.httpURL(uri) else { throw CardArtError.malformedURI(uri) }
        let metadata = try CardArtGateway.decode(try await fetcher.data(from: metadataURL))
        guard let image = metadata.image, let imageURL = CardArtGateway.httpURL(image) else { return nil }
        // Décision de Barth du 2026-11-16 : seuls les dessins en forme de carte deviennent la face ; un portrait carré
        // (campagnes de collection) laisse la carte de sa couleur.
        guard let face = try await CardArtGateway.face(from: try await fetcher.data(from: imageURL)) else { return nil }
        return CardArt(image: face.image, design: metadata.design, background: face.background.map(Color.init(uiColor:)))
    }
}

/// Les dessins des cartes du compte, lus une fois et gardés en mémoire. Jamais bloquant : tant qu'un dessin n'est pas là,
/// la carte s'affiche de sa couleur, exactement comme avant. Un échec n'est pas réessayé en boucle : seul le chargement
/// suivant (le Wallet tiré pour rafraîchir, de nouvelles cartes) lui donne une nouvelle chance.
@Observable
@MainActor
final class CardArtStore {
    private(set) var art: [String: CardArt] = [:]
    /// Cartes déjà demandées (trouvées, ou sans dessin) : on ne redemande pas à chaque affichage.
    private var asked: Set<String> = []
    private let reader: CardArtReading

    init(reader: CardArtReading) {
        self.reader = reader
    }

    func art(forKey key: String) -> CardArt? { art[key] }

    /// Charge les dessins manquants des cartes données, en parallèle. À appeler avec les soldes du Wallet.
    func load(cards: [ChipPublicKey]) async {
        let missing = cards.filter { !asked.contains($0.hex) }
        guard !missing.isEmpty else { return }
        for card in missing { asked.insert(card.hex) }
        await withTaskGroup(of: (String, Result<CardArt?, Error>).self) { group in
            for card in missing {
                group.addTask { [reader] in
                    do { return (card.hex, .success(try await reader.art(forCard: card))) } catch { return (card.hex, .failure(error)) }
                }
            }
            for await (key, read) in group {
                switch read {
                case .success(let found): art[key] = found
                case .failure: asked.remove(key)
                }
            }
        }
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Faux dessins : une image embarquée, pour le catalogue et les tests (rien n'est demandé au réseau).
struct MockCardArtReader: CardArtReading {
    /// Clés des cartes qui ont un dessin ; les autres restent de leur couleur.
    var withArt: Set<String> = []
    var design: String? = "Hamac"
    var delay: Duration = .milliseconds(300)

    func art(forCard publicKey: ChipPublicKey) async throws -> CardArt? {
        try await Task.sleep(for: delay)
        guard withArt.contains(publicKey.hex), let image = UIImage(named: "CardArtSample") else { return nil }
        return CardArt(image: image, design: design, background: CardArtGateway.backgroundColor(of: image).map(Color.init(uiColor:)))
    }
}
#endif

#if DESIGN_CATALOG
extension CardArtStore {
    /// Le catalogue : la carte de clé « art » porte le dessin d'exemple.
    static let catalog: CardArtStore = {
        let store = CardArtStore(reader: MockCardArtReader())
        if let image = UIImage(named: "CardArtSample") {
            store.art["art"] = CardArt(
                image: image, design: "Hamac", background: CardArtGateway.backgroundColor(of: image).map(Color.init(uiColor:))
            )
        }
        return store
    }()
}
#endif

extension EnvironmentValues {
    /// Les dessins des cartes, par clé publique : `ChimpCard` prend celui d'une carte quand il existe, et les écrans qui
    /// viennent de lire une carte (nommer une carte neuve, reconnexion) le **demandent** ; le Wallet les charge avec les
    /// soldes. `nil` dans les aperçus : pas de dessin, la carte garde sa couleur.
    @Entry var chimpCardArtStore: CardArtStore? = nil
}
