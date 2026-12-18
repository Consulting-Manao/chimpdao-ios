import Foundation
import stellarsdk

/// Réseaux, contrats et URLs de ChimpDAO. **Seul endroit** où ces valeurs sont écrites, hors le code publié, généré à côté
/// (`PublishedCode.swift`). Les identifiants des contrats viennent de `chimpdao-contracts/.config/stellar/`, et
/// `NetworkConfigTests` les compare à ces enregistrements.
struct ChimpNetworkConfig: Equatable, Sendable {
    let network: StellarNetwork
    let passphrase: String
    let endpoints: Endpoints
    let contracts: Contracts
    /// Le payeur de frais partagé d'avant les comptes de frais (clé **publique** seulement). Deux rôles lui restent :
    /// déployeur de chaque Main account né avant (son adresse en dépend : `ChimpAccountClient.predictedAddress`), et
    /// source des simulations en lecture seule, qui ne sont jamais envoyées (une source qui n'existe pas convient, vérifié
    /// sur testnet et mainnet le 2026-12-15).
    let legacyDeployer: String
    /// Émetteur de l'USDC du réseau (Circle).
    let usdcIssuer: String
    /// Testnet seulement : où obtenir de l'USDC de test à la main (`faucet` de l'USDC dans `chain/assets.ts`).
    /// `nil` sur mainnet (« mainnet: USDC must not carry a faucet »).
    let usdcFaucet: URL?
    /// Repère de l'horloge des ledgers (revue de sécurité F3) : un ledger vu fermé à une heure connue. Sans repère, le
    /// plafond ne s'appuie que sur le dernier ledger vu par ce téléphone.
    var ledgerAnchor: LedgerAnchor? = nil
    /// Fonctions proposées sur ce réseau (décision de Barth du 2026-10-19) : une fonction éteinte n'est nulle part
    /// visible, aucun onglet en erreur.
    var features: NetworkFeatures

    struct Endpoints: Equatable, Sendable {
        let rpc: URL
        let horizon: URL
        let explorer: URL
        let friendbot: URL?
    }

    struct Contracts: Equatable, Sendable {
        /// `pocket-factory`.
        let factory: String
        /// Registre des campagnes NFT (`collection`).
        let collection: String
        /// `nfc-nft` de la campagne par défaut : celle où le mode admin **enregistre** les nouvelles cartes, et celle
        /// qu'on interroge en premier pour retrouver la carte d'une puce. Une carte d'une autre campagne reste trouvée
        /// par le registre `collection` (`NfcNftClient.token`), vérifié sur le testnet le 2026-11-16.
        /// Testnet : `og` (« Chimp OG »), comme le terminal depuis le 2026-10-26 ; `chi4` (« Palta Chimpy ») reste lue.
        let nfcNft: String
        /// Routeur d'appels groupés.
        let router: String
        /// Admin des contrats (`chimpdao-contracts/.config/stellar/`).
        /// Sert seulement à avertir si la clé saisie dans le mode admin n'est pas celle-ci.
        let admin: String
        /// Le code publié du wallet d'une carte et du Main account (`PublishedCode.swift`, recopié des enregistrements
        /// de `chimpdao-contracts` par `scripts/sync-published-code.sh`). Revue de sécurité F-98949d6da3 et F-34b2d37c84 :
        /// tout hash que l'app fait signer ou sur lequel elle fait naître un compte vient d'ici, jamais d'une réponse
        /// du RPC.
        let pocketCode: PublishedCode
        let accountCode: PublishedCode

        func code(_ component: ContractComponent) -> PublishedCode {
            switch component {
            case .pocket: pocketCode
            case .account: accountCode
            }
        }
    }

    /// Boutique des cartes (« Buy a card » du Wallet). Même adresse quel que soit le réseau : c'est le
    /// site, pas la chaîne. Seul endroit où elle est écrite.
    static let cardShopURL = URL(string: "https://chimpdao.xyz/order/")!

    /// La demande à friendbot d'ouvrir `address` (testnet seulement), bornée à 15 s.
    func friendbotRequest(for address: String) -> URLRequest? {
        guard let friendbot = endpoints.friendbot, var url = URLComponents(url: friendbot, resolvingAgainstBaseURL: false) else { return nil }
        url.queryItems = [URLQueryItem(name: "addr", value: address)]
        return url.url.map { URLRequest(url: $0, timeoutInterval: 15) }
    }

    /// La source d'une simulation en lecture seule (un compte à séquence 0, jamais envoyé).
    func readAccount() throws -> Account {
        try Account(accountId: legacyDeployer, sequenceNumber: 0)
    }

    /// Page de l'explorateur pour une transaction (`explorerTx` dans `chain/env.ts`).
    func explorerURL(transactionHash: String) -> URL {
        endpoints.explorer.appending(path: "tx").appending(path: transactionHash)
    }

    func explorerURL(contract: String) -> URL {
        endpoints.explorer.appending(path: "contract").appending(path: contract)
    }

    static let testnet = ChimpNetworkConfig(
        network: .testnet,
        passphrase: "Test SDF Network ; September 2015",
        endpoints: Endpoints(
            // Gateway.fm plutôt que le RPC public de la SDF (celui du terminal) : même testnet, mêmes réponses, mais ~0,1 s
            // par appel au lieu de 1 à 4 s (mesuré le 2026-11-05, décision de Barth).
            rpc: URL(string: "https://soroban-rpc.testnet.stellar.gateway.fm")!,
            horizon: URL(string: "https://horizon-testnet.stellar.org")!,
            explorer: URL(string: "https://stellar.expert/explorer/testnet")!,
            friendbot: URL(string: "https://friendbot.stellar.org")!
        ),
        contracts: Contracts(
            factory: "CDWPHF7DRJ37GLFZGQDSO6RTX4QR75WTNKJUMFJRETQLIOAHFBU6RGYR",
            collection: "CDGFNWFN7ZKU4XDPNXOGDQ4JZ7SZCMXLL3PYFESOCCA2L5DM3ZBCPEKC",
            nfcNft: "CAHOJMBLANFG7YQGCY4BRWSQ5N5Q5FVM5D3WA4S5ZON3QSNP2OJDRJPT",
            router: "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI",
            admin: "GBLWPGXVH47YGMODIUHZJ7FETRISFU3TB7JGADTRIMU36OLWJ7PYEZ6M",
            pocketCode: .testnetPocket,
            accountCode: .testnetAccount
        ),
        legacyDeployer: "GDZE7UWGO3PS6R6RI6F3XIJLX7WGIEFD3X4YQO4AJH4LS3KDY6LLFXG2",
        usdcIssuer: "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5",
        usdcFaucet: URL(string: "https://faucet.circle.com/")!,
        // Ledger 5 223 554, fermé le 2026-10-16 à 09:02:37 UTC (retrait XOXNO de la carte n°7, lu sur la chaîne).
        ledgerAnchor: LedgerAnchor(ledger: 5_223_554, time: Date(timeIntervalSince1970: 1_792_141_357)),
        features: .all
    )

    /// Etherfuse (CETES), seulement si la fonction est allumée sur ce réseau : le seul accès à sa configuration.
    var etherfuse: IntegrationConfig.Etherfuse? { features.cetes ? integrations?.etherfuse : nil }

    /// Ondo (USDY), quand Grow est allumé sur ce réseau.
    var ondo: IntegrationConfig.Ondo? { features.grow ? integrations?.ondo : nil }

    /// Solv (SolvBTC, xSolvBTC), quand Grow est allumé sur ce réseau.
    var solv: IntegrationConfig.Solv? { features.grow ? integrations?.solv : nil }

    /// Les actifs qu'un émetteur peut geler ou reprendre (CETES d'Etherfuse, USDY d'Ondo) : leur gel est relu avant tout
    /// swap, et leur pot montre l'évolution de leur prix.
    var issuedAssets: [IssuedAsset] {
        let bonds = etherfuse.map { etherfuse in etherfuse.stablebonds.map { IssuedAsset(code: $0.code, contract: $0.contract, issuer: etherfuse.issuer) } } ?? []
        let usdy = ondo.map { [IssuedAsset(code: $0.usdy.code, contract: $0.usdy.contract, issuer: $0.issuer)] } ?? []
        return bonds + usdy
    }
}

/// Un actif dont l'émetteur garde des pouvoirs (gel, clawback) : le stablebond d'Etherfuse, l'USDY d'Ondo.
struct IssuedAsset: Equatable, Sendable {
    let code: String
    /// Son SAC.
    let contract: String
    let issuer: String
}

/// Les fonctions de l'app qu'on peut allumer ou éteindre pour chaque réseau, séparément.
struct NetworkFeatures: Equatable, Sendable {
    /// Swap (E3 à E6) : tuile du Wallet, bouton des tiroirs, « Swap again ».
    var swap: Bool
    /// Grow : l'onglet, les tuiles et le bouton des tiroirs, « See my position ».
    var grow: Bool
    /// « Add money » : depuis une autre blockchain (NEAR Intents, ROZO, CCTP).
    var addMoney: Bool
    /// CETES (Etherfuse) : l'actif, son prix, son pot dans Grow.
    var cetes: Bool
    /// Cartes DUOX acceptées (création de compte, ajout, reconnexion, carte qui dit oui). Éteint tant que F1 n'est pas
    /// fait (revue de sécurité : une DUOX ne signe que 16 octets du digest ; décision de Pamphile du 2026-10-19).
    var duoxCards: Bool

    static let all = NetworkFeatures(swap: true, grow: true, addMoney: true, cetes: true, duoxCards: true)
    static let none = NetworkFeatures(swap: false, grow: false, addMoney: false, cetes: false, duoxCards: false)
}

// MARK: Configuration de ce build

extension ChimpNetworkConfig {
    /// La configuration de la session, passée partout depuis `AppSession` : aucun service ne choisit son réseau lui-même.
    ///
    /// Le réseau choisi dans Réglages › Network l'emporte, dans toutes les apps. Sans choix, celui de la compilation :
    /// testnet avec `CHIMP_TESTNET` (Debug, Admin, Release), mainnet sinon (Beta pour TestFlight, Mainnet pour l'App Store).
    static func forThisBuild() -> ChimpNetworkConfig {
        switch ChimpNetworkChoice.current {
        case .mainnet: return .mainnet
        case .testnet: return .testnet
        case nil:
            #if CHIMP_TESTNET
            return .testnet
            #else
            return .mainnet
            #endif
        }
    }

    /// Mainnet, depuis le 2026-12-07 : contrats relevés dans `chimpdao-contracts/.config/stellar/*_mainnet*`, payeur de
    /// frais mainnet, repère de l'horloge lu sur un ledger mainnet (celui du testnet ferait refuser toutes les signatures).
    static let mainnet = ChimpNetworkConfig(
        network: .mainnet,
        passphrase: "Public Global Stellar Network ; September 2015",
        endpoints: Endpoints(
            rpc: URL(string: "https://rpc.lightsail.network")!,
            horizon: URL(string: "https://horizon.stellar.org")!,
            explorer: URL(string: "https://stellar.expert/explorer/public")!,
            friendbot: nil
        ),
        contracts: Contracts(
            // `chimpdao-contracts/.config/stellar/*_mainnet*`, relevé le 2026-12-07.
            factory: "CDD4EK5ILEECEZKTON3PC5YWQFMFODMG4X27TTNIZ7WQT3KUR5C7DWYU",
            // La collection n'a pas été redéployée : la migration l'a **mise à jour sur place**, donc elle garde son
            // adresse. Son registre `collections()` liste désormais les deux campagnes, `chi1` et `og`.
            collection: "CCWQBP7UOTSHMNEVE2P2DCLNI37CFA4WNPMUBNES5BH7QEEEUBXL7Y5Z",
            // `og` (« Chimp OG »), celle qui est câblée au factory — même choix que sur le testnet. `chi1`
            // (« Palta Chimpy », 14 jetons migrés) reste trouvée par le registre.
            nfcNft: "CD6TCEK4DUGLZJ77YGOIVLNHTQ2HDVBULNAX7MOKPMHCPB6LKSDNMEWA",
            router: "CAQZ4SWXVCSWMXP42TGMAFVMOPWSIBI27AUL3VHEOOEIEW6L4RXX2Y7W",
            // Admin mainnet ; seulement pour l'avertissement du mode admin.
            admin: "GAEUFBE244A4MFUCMGUPMHJ26MPHMDJSY4XX3UMKNVT4QTLSQHDPTN23",
            pocketCode: .mainnetPocket,
            accountCode: .mainnetAccount
        ),
        legacyDeployer: "GATMYDU4FEPGJUGFPAE4ADAWZPDUVLNSIX5A2QJ2JC67BNQV5LPGPCLW",
        usdcIssuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN",
        usdcFaucet: nil,
        // Lu sur le RPC mainnet le 2026-12-07 : ledger 65 875 703, fermé à 18:05:56 UTC.
        ledgerAnchor: LedgerAnchor(ledger: 65_875_703, time: Date(timeIntervalSince1970: 1_796_666_756)),
        // Allumé pour la tranche 3 (plan validé par Barth le 2026-12-11) : le swap, Grow et les CETES (échangés
        // sur Aquarius). Add money reste éteint, et les DUOX refusées tant que F1 n'est pas fait (décisions du 2026-10-19).
        features: NetworkFeatures(swap: true, grow: true, addMoney: false, cetes: true, duoxCards: false)
    )
}

/// Oracles de prix Reflector (SEP-40), **toujours sur mainnet et en lecture seule**, quel que soit le réseau de l'app
/// (décision du 2026-09-29). Valeurs du terminal.
struct PriceOracleConfig: Equatable, Sendable {
    /// RPC mainnet utilisé par le terminal pour les prix (Quasar).
    let rpc: URL
    let passphrase: String
    /// Flux « CEX & DEX », base USD.
    let cexFeed: String
    /// Flux « FX rates », base USD (repli pour les codes de devises).
    let fxFeed: String
    /// Compte source des simulations (`SIM_SOURCE`) : n'importe quelle adresse G valide, jamais lue ni utilisée pour envoyer.
    let simulationSource: String
    /// Échelle des prix des flux : 14 décimales (`ORACLE_ONE`).
    let decimals: Int
    /// Durée de validité d'un prix lu : l'échantillonnage des flux, 5 minutes (`RATES_TTL_MS`).
    let cacheDuration: Duration
    /// Stablecoins comptés à exactement 1 $ (`STABLE_USD`, décision produit : USDC = 1 $).
    let stableUSD: Set<String>
    /// Codes jamais demandés à Reflector : les stablebonds d'Etherfuse n'ont de prix que par l'API d'Etherfuse, pour
    /// l'affichage (décision de Barth du 2026-10-14), et l'USDY d'Ondo que par RedStone (2026-11-05). Un autre « CETES »
    /// ou « USDY » coté ailleurs ne serait pas le nôtre.
    var neverPriced: Set<String> = ["CETES", "USDY", "SOLVBTC", "XSOLVBTC"]

    static let reflector = PriceOracleConfig(
        rpc: URL(string: "https://rpc.lightsail.network")!,
        passphrase: "Public Global Stellar Network ; September 2015",
        cexFeed: "CAFJZQWSED6YAWZU3GWRTOCNPPCGBN32L7QV43XX5LZLFTK6JLN34DLN",
        fxFeed: "CBKGPWGKSKZF52CFHMTRR23TBWTPMRDIYZ4O2P5VS65BMHYH4DXMCJZC",
        simulationSource: "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAWHF",
        decimals: 14,
        cacheDuration: .seconds(5 * 60),
        stableUSD: ["USDC", "RLUSD", "USDT", "DAI", "PYUSD"]
    )
}
