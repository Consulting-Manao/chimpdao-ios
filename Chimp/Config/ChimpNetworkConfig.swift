import Foundation

/// Réseaux, contrats et URLs de ChimpDAO. **Seul endroit** où ces valeurs sont écrites (CLAUDE.md, « Config/ »).
/// Valeurs testnet transmises par Pamphile le 2026-09-29, identiques à `reference/terminal/src/chain/contracts.ts`.
struct ChimpNetworkConfig: Equatable, Sendable {
    let network: StellarNetwork
    let passphrase: String
    let endpoints: Endpoints
    let contracts: Contracts
    /// Serveur qui signe les frais (Cloudflare Worker, ARCHITECTURE §3.3). Pour l'onboarding :
    /// l'enregistrement (mint) ne l'utilise pas, c'est l'admin qui paie.
    let feeSignerURL: URL
    /// Compte G du payeur de frais (clé **publique** seulement, `VITE_STELLAR_FEE_PUBLIC` du terminal) :
    /// source de toutes les transactions payées par le serveur de frais, et déployeur des Main accounts
    /// (l'adresse d'un Main account en dépend, ARCHITECTURE §3.5). Transmis par Pamphile le 2026-09-29.
    let feePayer: String
    /// Émetteur de l'USDC du réseau (`USDC_ISSUER` de `chain/assets.ts`, ARCHITECTURE §2.4).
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
        /// Hash du wasm du Chimp account déjà installé.
        let accountWasmHash: String
        /// Routeur d'appels groupés.
        let router: String
        /// Admin des contrats (`chimp-agent`, `chimp-contracts/.config/stellar/`, ARCHITECTURE §2.4).
        /// Sert seulement à avertir si la clé saisie dans le mode admin n'est pas celle-ci.
        let admin: String
    }

    /// Boutique des cartes (« Buy a card » du Wallet). Même adresse quel que soit le réseau : c'est le
    /// site, pas la chaîne. Seul endroit où elle est écrite.
    static let cardShopURL = URL(string: "https://chimpdao.xyz/order/")!

    /// Page de l'explorateur pour une transaction (`explorerTx` dans `chain/env.ts`).
    func explorerURL(transactionHash: String) -> URL {
        endpoints.explorer.appending(path: "tx").appending(path: transactionHash)
    }

    static let testnet = ChimpNetworkConfig(
        network: .testnet,
        passphrase: "Test SDF Network ; September 2015",
        endpoints: Endpoints(
            // Gateway.fm plutôt que le RPC public de la SDF (celui du terminal) : même testnet, mêmes réponses, mais ~0,1 s
            // par appel au lieu de 1 à 4 s (mesuré le 2026-11-05, décision de Barth ; DESIGN_NOTES §13).
            rpc: URL(string: "https://soroban-rpc.testnet.stellar.gateway.fm")!,
            horizon: URL(string: "https://horizon-testnet.stellar.org")!,
            explorer: URL(string: "https://stellar.expert/explorer/testnet")!,
            friendbot: URL(string: "https://friendbot.stellar.org")!
        ),
        contracts: Contracts(
            factory: "CDWPHF7DRJ37GLFZGQDSO6RTX4QR75WTNKJUMFJRETQLIOAHFBU6RGYR",
            collection: "CDGFNWFN7ZKU4XDPNXOGDQ4JZ7SZCMXLL3PYFESOCCA2L5DM3ZBCPEKC",
            nfcNft: "CAHOJMBLANFG7YQGCY4BRWSQ5N5Q5FVM5D3WA4S5ZON3QSNP2OJDRJPT",
            accountWasmHash: "044275ac1be3fd505922fb0c564370331753fe808e31990b7e74ebf395614271",
            router: "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI",
            admin: "GBLWPGXVH47YGMODIUHZJ7FETRISFU3TB7JGADTRIMU36OLWJ7PYEZ6M"
        ),
        feeSignerURL: URL(string: "https://chimpdao-signer.tansu-964.workers.dev/")!,
        feePayer: "GDZE7UWGO3PS6R6RI6F3XIJLX7WGIEFD3X4YQO4AJH4LS3KDY6LLFXG2",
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
    /// La configuration de ce build, la seule de l'app (décision de Barth du 2026-10-19), choisie par la condition de
    /// compilation `CHIMP_TESTNET` (`project.pbxproj`). Passée partout depuis `AppSession` : aucun service ne choisit
    /// son réseau lui-même.
    ///
    /// Depuis le 2026-12-14, deux configurations sont sur le mainnet : « Beta » (schéma « Chimp Test »,
    /// `com.consulting-manao.chimp.test`), l'app de tous les TestFlight, qui passe au testnet par les réglages ; et
    /// « Mainnet » (schéma « Chimp Mainnet », `com.consulting-manao.chimp`), seulement pour la soumission à l'App Store.
    /// L'app publique (Release) reste sur le testnet.
    ///
    /// Depuis le 2026-10-23, **toutes** les autres sont sur le testnet : ChimpDAO 2.0.0 (Release) est l'app
    /// publique testnet (`CHIMP_TESTNET CHIMP_TESTNET_STORE`). Le mainnet reste prêt pour une version
    /// future : retirer ces deux conditions de la Release, et il démarre avec `mainnetDraft`. Mainnet incomplet : une
    /// erreur qui empêche l'app de démarrer, **jamais** un retour au testnet.
    static func forThisBuild() throws -> ChimpNetworkConfig {
        // Chimp Dev, Chimp Admin, Chimp Test : le réseau choisi dans les réglages l'emporte (`ChimpNetworkChoice`).
        // Dans l'app de l'App Store, ce choix n'existe pas et le réseau reste celui de la compilation.
        if let chosen = ChimpNetworkChoice.current {
            switch chosen {
            case .mainnet: return try mainnetDraft.complete()
            case .testnet: return ChimpNetworkConfig.testnet
            }
        }
        #if CHIMP_TESTNET
        var config = ChimpNetworkConfig.testnet
        #if CHIMP_TESTNET_STORE
        // App publique testnet (2026-10-22) : pas d'« Add money from another chain » (vrais prix et dépôts depuis
        // d'autres blockchains : on pourrait croire y déposer du vrai argent). Gardé dans Chimp Dev.
        config.features.addMoney = false
        #endif
        return config
        #else
        return try mainnetDraft.complete()
        #endif
    }

    /// Mainnet, complet depuis le 2026-12-07 : contrats relevés dans `chimpdao-contracts/.config/stellar/*_mainnet*`,
    /// payeur de frais mainnet, repère de l'horloge lu sur un ledger mainnet (celui du testnet ferait refuser toutes les
    /// signatures). `complete()` refuse toujours un brouillon auquel il manque une valeur.
    static let mainnetDraft = NetworkConfigDraft(
        network: .mainnet,
        passphrase: "Public Global Stellar Network ; September 2015",
        rpc: URL(string: "https://rpc.lightsail.network")!,
        horizon: URL(string: "https://horizon.stellar.org")!,
        explorer: URL(string: "https://stellar.expert/explorer/public")!,
        friendbot: nil,
        // Valeurs relevées le 2026-12-07 dans `reference/chimp-contracts/.config/stellar/*_mainnet*`, après la
        // migration mainnet que `docs/MAINNET-MIGRATION.md` donne comme « run as written, and verified on chain ».
        factory: "CDD4EK5ILEECEZKTON3PC5YWQFMFODMG4X27TTNIZ7WQT3KUR5C7DWYU",
        // La collection n'a pas été redéployée : la migration l'a **mise à jour sur place**, donc elle garde son
        // adresse. Son registre `collections()` liste désormais les deux campagnes, `chi1` et `og`.
        collection: "CCWQBP7UOTSHMNEVE2P2DCLNI37CFA4WNPMUBNES5BH7QEEEUBXL7Y5Z",
        // `og` (« Chimp OG »), celle qui est câblée au factory — même choix que sur le testnet. `chi1`
        // (« Palta Chimpy », 14 jetons migrés) reste trouvée par le registre.
        nfcNft: "CD6TCEK4DUGLZJ77YGOIVLNHTQ2HDVBULNAX7MOKPMHCPB6LKSDNMEWA",
        // Le **premier** wasm du compte, celui d'avant les passkeys : seulement le repli d'une factory sans
        // `fleet()`. Depuis le 2026-12-11, la factory mainnet publie la tête `99e5e4a5…` (passkeys, trois au plus ;
        // `fleet()` relu le 2026-12-14) : les comptes naissent dessus, carte ou passkey, et la création sans carte
        // est ouverte par la barrière de `PasskeyAvailability`. Les Main sur ce wasm se voient proposer la mise à jour.
        accountWasmHash: "51ab668924feb73e1c875cc769f293a8573d9126fa050d4ad4bcee7f7fdf90ce",
        router: "CAQZ4SWXVCSWMXP42TGMAFVMOPWSIBI27AUL3VHEOOEIEW6L4RXX2Y7W",
        // Admin mainnet actuel (ARCHITECTURE §2.4) ; seulement pour l'avertissement du mode admin, absent de la Release.
        admin: "GAEUFBE244A4MFUCMGUPMHJ26MPHMDJSY4XX3UMKNVT4QTLSQHDPTN23",
        // Même Worker que le testnet : c'est le champ `network` de la requête qui choisit le réseau
        // (Pamphile, 2026-12-07). Seul le payeur de frais diffère.
        feeSignerURL: URL(string: "https://chimpdao-signer.tansu-964.workers.dev/")!,
        // Vérifié sur Horizon le 2026-12-07 : le compte existe et porte 20 XLM.
        feePayer: "GATMYDU4FEPGJUGFPAE4ADAWZPDUVLNSIX5A2QJ2JC67BNQV5LPGPCLW",
        usdcIssuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN",
        usdcFaucet: nil,
        // Lu sur le RPC mainnet le 2026-12-07 : ledger 65 875 703, fermé à 18:05:56 UTC.
        ledgerAnchor: LedgerAnchor(ledger: 65_875_703, time: Date(timeIntervalSince1970: 1_796_666_756)),
        // Allumé pour la tranche 3 (plan validé par Barth le 2026-12-11) : le swap, Grow et les CETES (échangés
        // sur Aquarius). Add money reste éteint, et les DUOX refusées tant que F1 n'est pas fait (décisions du 2026-10-19).
        features: NetworkFeatures(swap: true, grow: true, addMoney: false, cetes: true, duoxCards: false)
    )
}

/// Une configuration réseau en cours de remplissage : `nil` = pas encore connu. `complete()` refuse tant qu'une
/// valeur manque, et dit lesquelles (comme `required` dans `chain/contracts.ts` du terminal).
struct NetworkConfigDraft: Equatable, Sendable {
    let network: StellarNetwork
    let passphrase: String
    let rpc: URL
    let horizon: URL
    let explorer: URL
    let friendbot: URL?
    let factory: String?
    let collection: String?
    let nfcNft: String?
    let accountWasmHash: String?
    let router: String?
    let admin: String?
    let feeSignerURL: URL?
    let feePayer: String?
    let usdcIssuer: String?
    let usdcFaucet: URL?
    let ledgerAnchor: LedgerAnchor?
    let features: NetworkFeatures

    /// Les valeurs qui manquent encore, par leur nom.
    var missing: [String] {
        let required: [(String, Any?)] = [
            ("contracts.factory", factory), ("contracts.collection", collection), ("contracts.nfcNft", nfcNft),
            ("contracts.accountWasmHash", accountWasmHash), ("contracts.router", router), ("contracts.admin", admin),
            ("feeSignerURL", feeSignerURL), ("feePayer", feePayer), ("usdcIssuer", usdcIssuer), ("ledgerAnchor", ledgerAnchor),
        ]
        return required.compactMap { name, value in
            if let text = value as? String { return text.isEmpty ? name : nil }
            return value == nil ? name : nil
        }
    }

    func complete() throws -> ChimpNetworkConfig {
        guard missing.isEmpty, let factory, let collection, let nfcNft, let accountWasmHash, let router, let admin,
              let feeSignerURL, let feePayer, let usdcIssuer, let ledgerAnchor else {
            throw NetworkConfigError.incomplete(network: network, missing: missing)
        }
        return ChimpNetworkConfig(
            network: network, passphrase: passphrase,
            endpoints: .init(rpc: rpc, horizon: horizon, explorer: explorer, friendbot: friendbot),
            contracts: .init(factory: factory, collection: collection, nfcNft: nfcNft, accountWasmHash: accountWasmHash, router: router, admin: admin),
            feeSignerURL: feeSignerURL, feePayer: feePayer, usdcIssuer: usdcIssuer, usdcFaucet: usdcFaucet, ledgerAnchor: ledgerAnchor,
            features: features
        )
    }
}

enum NetworkConfigError: Error, Equatable, LocalizedError {
    /// Des valeurs du réseau manquent : l'app ne démarre pas (écran « This build isn't ready »).
    case incomplete(network: StellarNetwork, missing: [String])

    var errorDescription: String? {
        switch self {
        case let .incomplete(network, missing):
            "The \(network.rawValue) configuration is incomplete: \(missing.joined(separator: ", "))."
        }
    }
}

/// Oracles de prix Reflector (SEP-40), **toujours sur mainnet et en lecture seule**, quel que soit le réseau de l'app
/// (décision du 2026-09-29, DESIGN_NOTES §12). Valeurs de `reference/terminal/src/chain/prices.ts`.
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
