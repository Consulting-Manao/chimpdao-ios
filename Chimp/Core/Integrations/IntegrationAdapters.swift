import Foundation
import stellarsdk

/// Un actif tel que les intégrations le manipulent : son code affiché et l'adresse de son contrat (SAC, ou jeton de parts).
struct IntegrationAsset: Equatable, Hashable, Sendable {
    let code: String
    let contract: String
}

// MARK: Échange (D2)

/// Une demande de devis : `amountIn` unités on-chain de `assetIn` contre `assetOut`.
struct SwapRequest: Equatable, Sendable {
    let assetIn: IntegrationAsset
    let assetOut: IntegrationAsset
    let amountIn: Int128
}

/// Un devis lu sur les contrats d'un protocole (simulation, rien n'est signé). **Affichage seulement** : l'exécution
/// redemande un devis juste avant de signer et signe son propre minimum (`ActionQuote` du terminal : « Display-only.
/// Execution always re-quotes and enforces its own slippage bounds »). Uniquement des quantités, jamais de dollars.
struct SwapQuote: Equatable, Sendable {
    let protocolID: String
    let request: SwapRequest
    /// Route complète, contrats des actifs (premier = donné, dernier = reçu).
    let route: [String]
    /// Quantité reçue attendue, unités on-chain.
    let amountOut: Int128
    /// Écart au prix des réserves (`Slippage.priceImpactBasisPoints`), si le protocole le connaît.
    let priceImpactBasisPoints: Int?
    /// Le contrat qui reçoit ce qui part (paire Soroswap, pool Aquarius, ou router d'un `swap_chained`) : la forme
    /// d'autorisation et la trace de « Check again » en dépendent.
    let firstHopVenue: String
    /// Les pools traversés, quand le protocole doit les nommer dans l'appel (Aquarius : `pool_index`). Vide pour Soroswap.
    var hops: [SwapHop] = []
}

/// Un pool traversé par un devis : ses deux jetons triés comme le veut le protocole, son identifiant (`pool_index`
/// d'Aquarius, 32 octets), son contrat et le jeton obtenu.
struct SwapHop: Equatable, Hashable, Sendable {
    let tokens: [String]
    let poolHash: Data
    let pool: String
    let tokenOut: String

    /// Le jeton donné à ce pool : l'autre des deux.
    var tokenIn: String? { tokens.first { $0 != tokenOut } }
}

/// Un protocole d'échange (Soroswap, Aquarius). Chaque adaptateur fournit le devis, l'appel, sa forme d'autorisation et
/// le décodage de ses bornes ; le Core vérifie que la simulation correspond exactement, et seule la carte signe.
@MainActor protocol SwapAdapter: Sendable {
    var id: String { get }
    var name: String { get }
    /// Devis pour `request`, `nil` s'il n'existe aucune route chez ce protocole. Les pannes réseau remontent.
    func quote(_ request: SwapRequest) async throws -> SwapQuote?
    /// L'appel qui exécute `quote` au nom de `authorizer` (qui reçoit aussi le résultat), au minimum signé `minimumOut`.
    func swapCall(for quote: SwapQuote, minimumOut: Int128, authorizer: String, now: UInt64) throws -> ContractCall
    /// Ce que cet appel fait signer.
    func authShape(for quote: SwapQuote) -> any AuthShape
    /// Les bornes que porte un appel de ce protocole (ce que l'écran de vérification affiche).
    func terms(of call: ContractCall) throws -> SignedTerms
    /// L'échéance que l'appel porte (secondes après la préparation), `nil` si le protocole n'en a pas.
    var deadlineSeconds: UInt64? { get }
    /// Un refus de ce protocole dit simplement (prix qui a bougé, pas de route…), `nil` pour toute autre erreur.
    func swapError(for error: Error) -> SwapError?
    /// La quantité reçue, lue dans la valeur rendue par l'appel exécuté (affichage seulement).
    func receivedUnits(_ returnValue: SCValXDR) -> Int128?
}

// MARK: Rendement (D1)

/// Un lieu où un protocole peut tenir une position (`StrategyVenue`) : un vault DeFindex, un pool Aquarius.
struct YieldVenue: Equatable, Sendable {
    /// Adresse du contrat (vault, pool).
    let id: String
    /// Nom affiché, choisi dans `Config/` (jamais lu sur la chaîne).
    let name: String
    let asset: IntegrationAsset
    /// Protocoles sous-jacents à afficher avec le risque (principe 6 : un vault DeFindex XLM passe par Blend).
    let underlyingProtocols: [String]
}

/// Une position lue sur la chaîne (`StrategyPosition`), typée au lieu du sac de chaînes du terminal.
struct YieldPosition: Equatable, Sendable {
    let protocolID: String
    let venueID: String
    /// L'adresse qui la détient et l'autorise (Main account ou Pocket).
    let holder: String
    /// Parts détenues, unités on-chain.
    let shares: Int128
    /// Valeur actuelle en actif du lieu, unités on-chain (quantité, jamais de dollars).
    let value: Int128
}
