import Foundation
import ImageIO
import UIKit
import SwiftUI
import Testing
@testable import ChimpDAO

/// Le dessin imprimé d'une carte (NFT), lu par Filebase : portage de `src/services/ipfs.ts` et `cards.ts` du site des
/// NFT. Valeurs relevées sur le vrai testnet le 2026-11-16.
struct CardArtTests {
    // MARK: Adresses

    @Test("Adresses : ipfs:// et toute autre passerelle passent par Filebase (ipfs.io ne sert plus les fichiers) ; toute autre adresse est refusée")
    func addresses() {
        let table: [(input: String, expected: String)] = [
            ("ipfs://bafyabc", "https://ipfs.filebase.io/ipfs/bafyabc"),
            // Ce que rend vraiment `token_uri(7)` de la campagne chi4.
            ("https://ipfs.io/ipfs/bafybeihfqx4pstq4au6ueuzj4ns2ovmw237zfh2z2qvz6rxssdjzlnpcna/7",
             "https://ipfs.filebase.io/ipfs/bafybeihfqx4pstq4au6ueuzj4ns2ovmw237zfh2z2qvz6rxssdjzlnpcna/7"),
            ("http://dweb.link/ipfs/bafy/3", "https://ipfs.filebase.io/ipfs/bafy/3"),
        ]
        for row in table {
            #expect(CardArtGateway.httpURL(row.input)?.absoluteString == row.expected, "\(row.input)")
        }
        // Revue de sécurité F-f1b2285211 : une adresse hors de la passerelle apprendrait qui ouvre son wallet, et quand.
        for elsewhere in ["https://nft.chimpdao.xyz/card/7", "http://tracker.example/card.png", "https://ipfs.filebase.io/ipns/chimp"] {
            #expect(CardArtGateway.httpURL(elsewhere) == nil, "\(elsewhere)")
        }
    }

    // MARK: Tailles

    /// Revue de sécurité F-5a8ab58907 : la passerelle ou l'auteur des métadonnées pourrait servir un dessin démesuré, et
    /// le Wallet le décoderait à chaque lancement.
    @Test("Un dessin se décode à la taille de l'écran ; un dessin qui annonce plus de pixels qu'une carte n'en a jamais est refusé sans être décodé")
    func sizes() async throws {
        // Une vraie carte OG fait 2022 × 1276 pixels, plus large que l'écran.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let card = UIGraphicsImageRenderer(size: CGSize(width: 2022, height: 1276), format: format).pngData { context in
            UIColor.brown.setFill()
            context.fill(context.format.bounds)
        }
        let face = try #require(try await CardArtGateway.face(from: card))
        #expect(face.image.cgImage?.width == CardArtGateway.decodedSide)

        // 8 000 × 5 064 pixels d'un bit : quelques kilo-octets de PNG, 40 millions de pixels.
        let (width, height) = (8_000, 5_064)
        let bits = CGDataProvider(data: Data(count: width / 8 * height) as CFData)
        let huge = try #require(bits.flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: width / 8,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(), provider: $0, decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent)
        })
        let png = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, huge, nil)
        #expect(CGImageDestinationFinalize(destination) && png.length < CardArtGateway.maximumBytes)
        await #expect(throws: CardArtError.tooLarge) { try await CardArtGateway.face(from: png as Data) }
    }

    @Test("Une passerelle qui envoie sans fin : la lecture s'arrête à la limite")
    func theGatewayCannotSendMore() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndlessGateway.self]
        var fetcher = FilebaseFetcher()
        fetcher.session = URLSession(configuration: configuration)
        await #expect(throws: CardArtError.tooLarge) { try await fetcher.data(from: try #require(URL(string: CardArtGateway.gateway + "bafy"))) }
    }

    // MARK: Métadonnées

    /// Les métadonnées d'une carte OG, telles que la passerelle les rend (campagne `og`, testnet et mainnet).
    static let ogMetadata = Data("""
    {
      "name": "Chimp · Hamac",
      "description": "Chimp OG card. Gone chillin', back in 5 bananas.",
      "image": "ipfs://bafybeiglve7xqybzoc5f6u6gd7x2aweithamlgy42bxyyhbi6k6vex65ay",
      "back_image": "ipfs://bafybeibou66hxyyczkvyp5vzrmmjsmgcq4wlfp74jyuzpdhjgrhqp7sdkq",
      "attributes": [
        { "trait_type": "Edition", "value": "OG" },
        { "trait_type": "Design", "value": "Hamac" },
        { "trait_type": "Code", "value": "1a" }
      ]
    }
    """.utf8)

    @Test("Métadonnées : carte OG (la face, le dos, le dessin, l'édition), carte de collection sans dessin ni dos, attribut numérique lu, illisible = erreur et jamais un dessin vide")
    func metadata() throws {
        let og = try CardArtGateway.decode(Self.ogMetadata)
        #expect(og.name == "Chimp · Hamac")
        #expect(og.image == "ipfs://bafybeiglve7xqybzoc5f6u6gd7x2aweithamlgy42bxyyhbi6k6vex65ay")
        #expect(og.backImage == "ipfs://bafybeibou66hxyyczkvyp5vzrmmjsmgcq4wlfp74jyuzpdhjgrhqp7sdkq")
        #expect(og.design == "Hamac")
        #expect(og.edition == "OG")
        #expect(og.attributes["Code"] == "1a")

        // Palta Chimpy, campagne chi4.
        let collection = try CardArtGateway.decode(Data("""
        {"attributes": [{"trait_type": "Background", "value": "pink"}, {"trait_type": "Headwear", "value": "stellar_cap"}],
         "image": "https://ipfs.io/ipfs/bafybeihen2ofzjprjcbpw7aopvcbcxg7opeugdoebix4rsa3b3xh3fqwve/7.png",
         "name": "Palta Chimpy #7"}
        """.utf8))
        #expect(collection.name == "Palta Chimpy #7")
        #expect(collection.design == nil)
        #expect(collection.backImage == nil)
        #expect(collection.attributes["Background"] == "pink")

        let numeric = try CardArtGateway.decode(Data(#"{"attributes":[{"trait_type":"Code","value":12},{"value":"orphan"},{"trait_type":"X","value":{"a":1}}]}"#.utf8))
        #expect(numeric.attributes == ["Code": "12"])

        #expect(throws: CardArtError.malformedMetadata) { try CardArtGateway.decode(Data("[1,2]".utf8)) }
    }

    // MARK: Forme

    @Test("Seul un dessin en forme de carte devient la face")
    func cardShaped() {
        // La vraie carte OG « Hamac ».
        #expect(CardArtGateway.isCardShaped(width: 2022, height: 1276))
        // Le vrai Palta Chimpy n°7 : carré, donc refusé (décision de Barth du 2026-11-16).
        #expect(!CardArtGateway.isCardShaped(width: 2048, height: 2048))
        #expect(!CardArtGateway.isCardShaped(width: 1920, height: 1080), "16:9 n'est pas une carte")
        #expect(!CardArtGateway.isCardShaped(width: 0, height: 0))
        // Tolérance : un rognage de quelques pour cent reste une carte.
        #expect(CardArtGateway.isCardShaped(width: 1000, height: 650))
    }

    // MARK: Couleur de fond

    /// Un dessin fabriqué : un fond uni, et un personnage qui mange le milieu. Les bords ne voient que le fond.
    private func drawing(background: UIColor, subject: UIColor) -> UIImage {
        let size = CGSize(width: 200, height: 126)
        return UIGraphicsImageRenderer(size: size).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            subject.setFill()
            context.fill(CGRect(x: 40, y: 25, width: 120, height: 76))
        }
    }

    @Test("Le fond du dessin est relevé sur ses bords : ni le personnage au milieu, ni des traits de motif ; une image trop petite : pas de couleur")
    func backgroundColor() throws {
        // Le brun des cartes OG, à peu près.
        let taupe = UIColor(red: 0.42, green: 0.37, blue: 0.31, alpha: 1)
        func channels(_ color: UIColor) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            return (r, g, b)
        }

        let found = channels(try #require(CardArtGateway.backgroundColor(of: drawing(background: taupe, subject: .black))))
        #expect(abs(found.r - 0.42) < 0.02 && abs(found.g - 0.37) < 0.02 && abs(found.b - 0.31) < 0.02)

        // Quelques traits plus sombres, comme le motif imprimé sur une vraie carte : le fond l'emporte, les traits sont minoritaires.
        let size = CGSize(width: 200, height: 126)
        let patterned = UIGraphicsImageRenderer(size: size).image { context in
            taupe.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.black.withAlphaComponent(0.5).setFill()
            for x in stride(from: 0, to: 200, by: 24) {
                context.fill(CGRect(x: x, y: 0, width: 3, height: 126))
            }
        }
        let striped = channels(try #require(CardArtGateway.backgroundColor(of: patterned)))
        #expect(abs(striped.r - 0.42) < 0.06 && abs(striped.g - 0.37) < 0.06 && abs(striped.b - 0.31) < 0.06)

        #expect(CardArtGateway.backgroundColor(of: drawing(background: .brown, subject: .black), side: 2) == nil,
                "Trop petite pour être échantillonnée : le bandeau garde la couleur de la carte")
    }

    // MARK: Lecture complète

    @Test("Le bandeau d'un tiroir : le fond du dessin quand il est affiché, la couleur de la carte sinon")
    @MainActor
    func bannerFollowsTheDesign() {
        let taupe = Color(uiColor: UIColor(red: 0.42, green: 0.37, blue: 0.31, alpha: 1))
        let art = CardArt(image: UIImage(), design: "Hamac", background: taupe)
        let reader: (String) -> CardArt? = { $0 == "04ab" ? art : nil }

        // Le dessin est affiché (la clé n'est passée que dans ce cas) : son fond.
        let withDesign = ChimpDrawerScene.card(name: "Jungle", color: .pink, number: "0011", key: "04ab")
        #expect(withDesign.banner(art: reader) == taupe)
        // Une couleur choisie : rien ne change.
        let withColour = ChimpDrawerScene.card(name: "Jungle", color: .pink, number: "0011")
        #expect(withColour.banner(art: reader) == ChimpCardColor.pink.sceneBanner)
        // Dessin pas encore arrivé : la couleur, en attendant.
        let pending = ChimpDrawerScene.card(name: "Jungle", color: .pink, number: "0011", key: "04ff")
        #expect(pending.banner(art: reader) == ChimpCardColor.pink.sceneBanner)
        #expect(ChimpDrawerScene.main.banner(art: reader) == Color(.chimpCardLeaf))
    }

    @Test("Le magasin ne demande qu'une fois par carte, une carte sans dessin reste de sa couleur, et un dessin qui n'a pas pu être lu est redemandé au chargement suivant (Wallet tiré pour rafraîchir)")
    @MainActor
    func storeAsksOnce() async {
        let reader = CountingReader()
        let store = CardArtStore(reader: reader)
        let withArt = MockChipReader.secp256k1Key
        let without = MockChipReader.p256Key
        reader.art = [withArt.hex: CardArt(image: UIImage(), design: "Hamac")]
        reader.failing = [withArt.hex]

        await store.load(cards: [withArt, without])
        #expect(store.art(forKey: withArt.hex) == nil, "Réseau en panne : la carte garde sa couleur")
        #expect(store.art(forKey: without.hex) == nil)
        #expect(reader.calls == 2)

        reader.failing = []
        await store.load(cards: [withArt, without])
        #expect(store.art(forKey: withArt.hex)?.design == "Hamac")
        #expect(reader.calls == 3, "Seul l'échec est redemandé")

        await store.load(cards: [withArt, without])
        #expect(reader.calls == 3, "déjà demandées : rien de plus")
    }

    final class CountingReader: CardArtReading {
        var art: [String: CardArt] = [:]
        /// Cartes dont la lecture échoue (réseau).
        var failing: Set<String> = []
        private(set) var calls = 0
        func art(forCard publicKey: ChipPublicKey) async throws -> CardArt? {
            calls += 1
            if failing.contains(publicKey.hex) { throw URLError(.notConnectedToInternet) }
            return art[publicKey.hex]
        }
    }
}

/// Une passerelle qui envoie, sans annoncer de taille, un Mo après l'autre jusqu'à dépasser la limite.
private nonisolated final class EndlessGateway: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let megabyte = Data(count: 1 << 20)
        for _ in 0...(CardArtGateway.maximumBytes / megabyte.count) { client?.urlProtocol(self, didLoad: megabyte) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
