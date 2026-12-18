import Foundation

/// Retrouver son compte après un changement de réseau, sans retaper sa carte.
///
/// **Pourquoi ça ne peut pas être le même compte.** Dans un wallet Stellar ordinaire, le compte *est*
/// une paire de clés : son adresse `G…` est la clé publique elle-même, identique sur tous les réseaux.
/// On bascule, on retrouve « le même compte ». Un compte Chimp est un **contrat**, et l'adresse d'un
/// contrat se calcule ainsi : `sha256(identifiant du réseau ‖ déployeur ‖ sel)`. Le réseau est dans le
/// hachage, donc deux réseaux donnent deux adresses, même avec le même sel et le même déployeur. Ce
/// n'est pas un choix de l'app, c'est Soroban.
///
/// **Ce qui, lui, est le même : la carte.** Sa puce garde une seule clé privée, qui se moque du
/// réseau — elle joue ici le rôle qu'une phrase secrète joue ailleurs. Plutôt que de redemander un
/// tap après chaque bascule, on reprend donc les cartes que ce téléphone connaît déjà, de n'importe
/// quel réseau (ce ne sont que des clés publiques et des noms, aucun secret), et on demande à la
/// **chaîne du réseau d'arrivée** si l'une d'elles y a un compte.
///
/// La chaîne reste seule juge : un fichier local ne sert qu'à savoir *quelles cartes essayer*.
enum CrossNetworkAccountFinder {
    /// Les cartes qu'un fichier connaît, sans doublon, les plus probables d'abord : le compte affiché,
    /// puis les autres comptes ouverts, puis les comptes fermés par « Disconnect ».
    ///
    /// Les `cardHints` ne sont pas repris : ils ne portent qu'une clé, sans nom ni couleur, et une
    /// carte qui compte pour la personne est forcément dans l'un des trois ensembles ci-dessus.
    static func knownCards(in wallet: LocalWallet) -> [SavedCard] {
        let accounts = [wallet.account].compactMap { $0 } + (wallet.otherAccounts ?? [])
            + (wallet.disconnectedAccounts ?? [])
        var seen = Set<String>()
        return accounts.flatMap(\.cards).filter { seen.insert($0.publicKey).inserted }
    }

    /// Les fichiers des **autres** réseaux. Chaque réseau a le sien, donc basculer ne mélange jamais
    /// deux réseaux : on vient seulement y lire quelles cartes essayer.
    static func otherNetworkWallets(besides network: StellarNetwork) -> [LocalWallet] {
        [StellarNetwork.testnet, .mainnet]
            .filter { $0 != network }
            .compactMap { try? FileLocalWalletStore(network: $0).load() }
    }
}

/// Ce que la recherche a conclu, pour que l'écran le **dise** au lieu de laisser deviner.
enum CrossNetworkOutcome: Equatable {
    /// Ce téléphone ne connaît aucune carte d'un autre réseau, ou leurs comptes d'ici en ont été déconnectés : accueil normal.
    case nothingKnown
    /// Le compte a été retrouvé et ouvert.
    case opened(account: String)
    /// Le compte d'une carte est ici, mais rien ne l'a ouvert : sans tap, seul le propriétaire de l'iPhone (Face ID ou son
    /// code) peut l'ouvrir, et il ne l'a pas fait (annulé, refusé, iPhone sans code), ou le wallet n'a pas pu s'écrire. La
    /// carte l'ouvre d'un tap.
    case found(account: String, card: SavedCard)
    /// Les cartes connues existent, mais aucune n'a encore de compte **ici**. C'est le cas courant
    /// d'un premier passage sur un réseau : il n'y a rien à retrouver, il y a un compte à créer.
    case noAccountYet(cards: [SavedCard])
    /// Les cartes connues désignent ici **plusieurs** comptes différents. On n'en choisit aucun : la
    /// personne tape celle qu'elle veut ouvrir.
    case several(accounts: [String], cards: [SavedCard])
}

/// Le geste lui-même : à l'arrivée sur un réseau où ce téléphone n'a pas de compte, essayer les cartes
/// qu'il connaît d'ailleurs, et ouvrir le compte de la première qui en a un ici.
@MainActor
struct CrossNetworkSignIn {
    let session: AppSession
    let resolver: any CardResolving
    /// Face ID ou le code de l'iPhone (`AppLock.verifyOwner`) : vrai si le propriétaire est vérifié. Demandé seulement quand
    /// un compte s'ouvrirait.
    let verifyOwner: @MainActor () async -> Bool
    /// Injecté dans les tests ; en vrai, les fichiers des autres réseaux.
    var otherWallets: @MainActor (StellarNetwork) -> [LocalWallet] = CrossNetworkAccountFinder.otherNetworkWallets

    /// Ce que la recherche a trouvé, et ce qu'elle en a fait.
    ///
    /// On interroge **toutes** les cartes au lieu de s'arrêter à la première. Deux cartes réunies sur
    /// un compte d'un réseau ne le sont pas forcément sur un autre : le regroupement des cartes en
    /// compte est un fait **propre à chaque chaîne**, écrit par une signature sur cette chaîne. Si les
    /// cartes connues désignent ici deux comptes différents, en ouvrir un au hasard cacherait l'autre.
    ///
    /// Jamais d'erreur à l'écran : une lecture ratée compte comme « cette carte n'a rien dit ».
    @discardableResult
    func run() async -> CrossNetworkOutcome {
        // Un compte est déjà ouvert sur ce réseau : il n'y a rien à retrouver.
        guard session.wallet.account == nil else { return .nothingKnown }

        let cards = otherWallets(session.network).flatMap { CrossNetworkAccountFinder.knownCards(in: $0) }
        var seen = Set<String>()
        let known = cards.filter { seen.insert($0.publicKey).inserted }
        guard !known.isEmpty else { return .nothingKnown }

        // Un compte que la personne a déconnecté de ce téléphone, sur ce réseau, ne se rouvre pas de lui-même (X-6040a350fb).
        let disconnected = Set((session.wallet.disconnectedAccounts ?? []).map(\.address))
        var found: [(account: String, card: SavedCard)] = []
        for card in known {
            guard let bytes = Data(hex: card.publicKey), let key = try? ChipPublicKey(bytes) else { continue }
            // Aucun indice : le compte d'un autre réseau n'existe pas ici, le proposer ferait perdre
            // une lecture et pourrait faire conclure à tort.
            guard let resolution = try? await resolver.resolve(key, hint: nil) else { continue }
            guard case .signIn(let account, _) = resolution else { continue }
            found.append((account, card))
        }

        let accounts = Set(found.map(\.account)).subtracting(disconnected)
        switch accounts.count {
        case 0 where !found.isEmpty:
            return .nothingKnown
        case 0:
            return .noAccountYet(cards: known)
        case 1:
            guard let account = accounts.first, let card = found.first(where: { $0.account == account })?.card else {
                return .noAccountYet(cards: known)
            }
            // Les lectures prennent du temps : un compte ouvert entre-temps (un tap) n'est jamais remplacé. Puis, sans tap,
            // rien ne prouve que la personne qui tient l'iPhone est celle du compte : Face ID ou le code d'abord.
            guard session.wallet.account == nil else { return .nothingKnown }
            guard await verifyOwner() else { return .found(account: account, card: card) }
            // La carte garde son nom, sa couleur et son dessin : c'est le même objet dans la main de la personne. Son
            // wallet et son numéro sont ceux de l'autre réseau : ils seront lus sur celui-ci (H4-a). Les autres cartes
            // du compte viendront de la chaîne.
            let record = SavedCard(publicKey: card.publicKey, chip: card.chip, name: card.name, color: card.color, usesDesign: card.usesDesign)
            guard (try? session.signIn(account: account, card: record)) != nil else { return .found(account: account, card: card) }
            return .opened(account: account)
        default:
            return .several(accounts: accounts.sorted(), cards: found.filter { accounts.contains($0.account) }.map(\.card))
        }
    }
}

/// Ce que l'accueil dit à l'arrivée sur un réseau, pour que personne n'ait à deviner.
struct CrossNetworkNote: Equatable {
    let title: String
    let detail: String
}
