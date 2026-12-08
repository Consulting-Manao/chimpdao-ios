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
        let accounts = [wallet.account].compactMap { $0 } + (wallet.otherAccounts ?? []) + (wallet.disconnectedAccounts ?? [])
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

/// Le geste lui-même : à l'arrivée sur un réseau où ce téléphone n'a pas de compte, essayer les cartes
/// qu'il connaît d'ailleurs, et ouvrir le compte de la première qui en a un ici.
@MainActor
struct CrossNetworkSignIn {
    let session: AppSession
    let resolver: any CardResolving
    /// Injecté dans les tests ; en vrai, les fichiers des autres réseaux.
    var otherWallets: (StellarNetwork) -> [LocalWallet] = CrossNetworkAccountFinder.otherNetworkWallets

    /// L'adresse ouverte, ou `nil` si aucune carte connue n'a de compte ici — ou si elles n'en
    /// désignent pas le **même**.
    ///
    /// Ce dernier cas est la raison pour laquelle on interroge **toutes** les cartes au lieu de
    /// s'arrêter à la première. Deux cartes réunies sur un compte d'un réseau ne le sont pas
    /// forcément sur un autre : le regroupement des cartes en compte est un fait **propre à chaque
    /// chaîne**, écrit par une signature sur cette chaîne. Si les cartes connues désignent ici deux
    /// comptes différents, en ouvrir un au hasard cacherait l'autre. On laisse alors l'accueil
    /// normal : la personne tape la carte qu'elle veut, et choisit elle-même.
    ///
    /// Silencieux : une lecture ratée laisse simplement l'onboarding se présenter, elle ne montre
    /// jamais d'erreur.
    @discardableResult
    func run() async -> String? {
        // Un compte est déjà ouvert sur ce réseau : il n'y a rien à retrouver.
        guard session.wallet.account == nil else { return nil }

        let cards = otherWallets(session.network).flatMap(CrossNetworkAccountFinder.knownCards(in:))
        var seen = Set<String>()
        var found: [(account: String, card: SavedCard)] = []
        for card in cards where seen.insert(card.publicKey).inserted {
            guard let bytes = Data(hex: card.publicKey), let key = try? ChipPublicKey(bytes) else { continue }
            // Aucun indice : le compte d'un autre réseau n'existe pas ici, le proposer ferait perdre
            // une lecture et pourrait faire conclure à tort.
            guard let resolution = try? await resolver.resolve(key, hint: nil) else { continue }
            guard case .signIn(let account, _) = resolution else { continue }
            found.append((account, card))
        }

        let accounts = Set(found.map(\.account))
        guard accounts.count == 1, let account = accounts.first else { return nil }
        // La carte garde le nom et la couleur qu'elle avait sur l'autre réseau : c'est le même objet
        // dans la main de la personne. Les autres cartes du même compte viendront de la chaîne.
        try? session.signIn(account: account, card: found[0].card)
        return account
    }
}
