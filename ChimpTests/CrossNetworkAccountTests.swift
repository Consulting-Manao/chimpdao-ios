import Foundation
import Testing
@testable import ChimpDAO

/// Changer de réseau sans retaper sa carte (demande de Barth du 2026-12-08).
///
/// L'adresse d'un compte Chimp contient le réseau dans son calcul, donc elle ne peut pas être la même
/// des deux côtés. La carte, elle, l'est : c'est par elle qu'on retrouve son compte.
@MainActor
struct CrossNetworkAccountTests {
    private let testnetAccount = "CBQLAV2TUVCGRT4ECUIJVAKSP6VHLUGTJRK6RE3M3PXALJ5VTLP25VKA"
    private let mainnetAccount = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"

    /// Clé de carte valide : 65 octets commençant par `04`.
    private func key(_ byte: UInt8) -> String {
        (Data([0x04]) + Data(repeating: byte, count: 64)).hexString
    }

    private func card(_ byte: UInt8, name: String? = nil, color: String? = nil) -> SavedCard {
        SavedCard(publicKey: key(byte), chip: "infineon2Go", tokenID: 7, pocket: nil, name: name, color: color)
    }

    /// Résolveur factice : il répond ce qu'on lui a préparé, par clé.
    private final class FakeResolver: CardResolving {
        var accounts: [String: String] = [:]
        var failing: Set<String> = []
        /// Ce qui se passe sur le téléphone pendant la lecture.
        var meanwhile: () throws -> Void = {}
        private(set) var asked: [String] = []

        func resolve(_ publicKey: ChipPublicKey, hint: String?) async throws -> CardResolution {
            asked.append(publicKey.hex)
            try meanwhile()
            if failing.contains(publicKey.hex) { throw ChipError.timeout }
            guard let account = accounts[publicKey.hex] else { return .orphan(lastKnown: nil) }
            return .signIn(account: account, source: .pocket)
        }

        func state(of publicKey: ChipPublicKey) async throws -> CardState {
            throw ChipError.timeout
        }
    }

    /// Le propriétaire de l'iPhone : donne Face ID ou non, compte les demandes.
    private final class Owner {
        let verified: Bool
        private(set) var asked = 0
        init(verified: Bool = true) { self.verified = verified }
        func verify() async -> Bool {
            asked += 1
            return verified
        }
    }

    private func session(_ wallet: LocalWallet = LocalWallet()) -> AppSession {
        AppSession(store: InMemoryLocalWalletStore(wallet), config: .testnet)
    }

    // MARK: Quelles cartes essayer

    /// Une carte qui est dans deux comptes du même fichier n'est essayée qu'une fois.
    @Test("Cartes à essayer : celles de tous les comptes que le téléphone connaît (le compte affiché d'abord), chacune une seule fois ; un portefeuille vide n'en connaît aucune")
    func knownCards() {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: mainnetAccount, cards: [card(0x11)])
        wallet.otherAccounts = [SavedAccount(address: testnetAccount, cards: [card(0x22)])]
        wallet.disconnectedAccounts = [SavedAccount(address: "CZZZ", cards: [card(0x33), card(0x11)])]

        let keys = CrossNetworkAccountFinder.knownCards(in: wallet).map(\.publicKey)
        #expect(keys == [key(0x11), key(0x22), key(0x33)])
        #expect(CrossNetworkAccountFinder.knownCards(in: LocalWallet()).isEmpty)
    }

    // MARK: Retrouver le compte

    /// Le cas qui compte : on arrive sur un réseau sans compte, une carte connue d'ailleurs en a un
    /// ici, et il s'ouvre — sans tap, mais pas sans le propriétaire de l'iPhone (Face ID ou son code).
    /// Sans lui, rien ne s'ouvre : l'accueil dit que le compte est là, et la carte l'ouvre d'un tap.
    @Test("Une carte connue d'un autre réseau ouvre son compte ici sans tap, après Face ID ; elle garde son nom, sa couleur et son dessin, pas le wallet ni le numéro de l'autre réseau")
    func aKnownCardOpensItsAccountOnTheNewNetwork() async {
        var known = card(0x11, name: "Ma carte", color: "banana")
        known.pocket = testnetAccount
        known.usesDesign = false
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [known])
        let resolver = FakeResolver()
        resolver.accounts[key(0x11)] = mainnetAccount

        let refused = Owner(verified: false)
        let stranger = session()
        let notOpened = await CrossNetworkSignIn(
            session: stranger, resolver: resolver, verifyOwner: refused.verify, otherWallets: { _ in [other] }
        ).run()
        #expect(notOpened == .found(account: mainnetAccount, card: known) && refused.asked == 1)
        #expect(stranger.wallet.account == nil, "Ni Face ID ni le code : rien ne s'ouvre")

        let session = session()
        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, verifyOwner: Owner().verify, otherWallets: { _ in [other] }
        ).run()

        #expect(found == .opened(account: mainnetAccount))
        #expect(session.wallet.account?.address == mainnetAccount)
        // La carte garde son nom, sa couleur et son dessin : c'est le même objet dans la main. Son wallet et son numéro
        // sont ceux de l'autre réseau : ils seront lus sur celui-ci.
        let saved = session.wallet.account?.cards.first
        #expect(saved == SavedCard(publicKey: key(0x11), chip: "infineon2Go", name: "Ma carte", color: "banana", usesDesign: false))
    }

    /// « Disconnect this phone » tient : un compte déconnecté de ce téléphone sur ce réseau ne se rouvre pas de lui-même,
    /// et rien n'est demandé. Une autre carte, qui a son propre compte ici, l'ouvre encore.
    @Test("Un compte déconnecté de ce téléphone ne se rouvre pas d'un autre réseau ; le compte d'une autre carte s'ouvre encore")
    func aDisconnectedAccountStaysClosed() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])
        var here = LocalWallet()
        here.disconnectedAccounts = [SavedAccount(address: mainnetAccount, cards: [card(0x11)])]
        let resolver = FakeResolver()
        resolver.accounts[key(0x11)] = mainnetAccount

        let owner = Owner()
        let session = session(here)
        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, verifyOwner: owner.verify, otherWallets: { _ in [other] }
        ).run()
        #expect(found == .nothingKnown && owner.asked == 0)
        #expect(session.wallet.account == nil)

        resolver.accounts[key(0x22)] = "CDIFFERENT"
        let reopened = await CrossNetworkSignIn(
            session: session, resolver: resolver, verifyOwner: owner.verify, otherWallets: { _ in [other] }
        ).run()
        #expect(reopened == .opened(account: "CDIFFERENT") && owner.asked == 1)
    }

    /// Aucune carte connue n'a de compte ici : rien ne s'ouvre, et l'accueil normal reste.
    @Test("Aucune carte connue n'a de compte ici : rien ne s'ouvre, l'accueil normal reste et les cartes sont rendues pour les nommer")
    func noAccountHereLeavesOnboardingAlone() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11)])

        let session = session()
        let owner = Owner()
        let found = await CrossNetworkSignIn(
            session: session, resolver: FakeResolver(), verifyOwner: owner.verify, otherWallets: { _ in [other] }
        ).run()

        guard case .noAccountYet(let cards) = found else { Issue.record("Attendu : pas encore de compte, reçu \(found)"); return }
        #expect(cards.count == 1, "La carte connue est rendue, pour pouvoir la nommer à l'écran")
        #expect(session.wallet.account == nil && owner.asked == 0, "Face ID n'est demandé que pour ouvrir un compte")
    }

    /// Une lecture qui échoue ne fait pas abandonner : la carte suivante est essayée.
    @Test("Une lecture qui échoue ne fait pas abandonner : la carte suivante est essayée")
    func aFailedReadMovesOnToTheNextCard() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])

        let resolver = FakeResolver()
        resolver.failing = [key(0x11)]
        resolver.accounts[key(0x22)] = mainnetAccount

        let session = session()
        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, verifyOwner: Owner().verify, otherWallets: { _ in [other] }
        ).run()

        #expect(found == .opened(account: mainnetAccount))
        #expect(resolver.asked == [key(0x11), key(0x22)])
    }

    /// Un compte est déjà ouvert sur ce réseau : on ne touche à rien et on n'interroge pas la chaîne. Ouvert d'un tap pendant
    /// les lectures : gardé aussi, sans demander Face ID.
    @Test("Un compte déjà ouvert sur ce réseau n'est jamais remplacé, et la chaîne n'est pas interrogée ; ouvert pendant la recherche, il reste aussi")
    func anOpenAccountIsNeverReplaced() async {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: mainnetAccount, cards: [])
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11)])

        let resolver = FakeResolver()
        resolver.accounts[key(0x11)] = "CAUTRE"
        let session = session(wallet)
        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, verifyOwner: Owner().verify, otherWallets: { _ in [other] }
        ).run()

        #expect(found == .nothingKnown)
        #expect(session.wallet.account?.address == mainnetAccount)
        #expect(resolver.asked.isEmpty, "Aucune lecture inutile")

        let arriving = self.session()
        let owner = Owner()
        resolver.meanwhile = { try arriving.signIn(account: self.mainnetAccount, card: self.card(0x22)) }
        let late = await CrossNetworkSignIn(
            session: arriving, resolver: resolver, verifyOwner: owner.verify, otherWallets: { _ in [other] }
        ).run()
        #expect(late == .nothingKnown)
        #expect(arriving.wallet.account?.address == mainnetAccount && owner.asked == 0)
    }

    /// Le cas que Barth a soulevé : deux cartes réunies sur un compte du testnet peuvent très bien
    /// appartenir à **deux comptes différents** sur le mainnet, parce que le regroupement des cartes
    /// en compte est propre à chaque chaîne. En ouvrir un au hasard cacherait l'autre : on n'ouvre
    /// rien et on laisse la personne taper la carte qu'elle veut.
    @Test("Deux cartes d'un même compte qui ont deux comptes différents ici : rien ne s'ouvre, la personne choisit sa carte")
    func cardsPointingToDifferentAccountsOpenNothing() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])

        let resolver = FakeResolver()
        resolver.accounts[key(0x11)] = mainnetAccount
        resolver.accounts[key(0x22)] = "CDIFFERENT"

        let session = session()
        let owner = Owner()
        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, verifyOwner: owner.verify, otherWallets: { _ in [other] }
        ).run()
        #expect(owner.asked == 0)

        guard case .several(let accounts, _) = found else { Issue.record("Attendu : plusieurs comptes, reçu \(found)"); return }
        #expect(accounts.count == 2, "Deux comptes possibles : on ne choisit pas à la place de la personne")
        #expect(session.wallet.account == nil)
        #expect(resolver.asked.count == 2, "Les deux cartes ont été interrogées, pas seulement la première")
    }

    /// Deux cartes qui, ici aussi, sont sur le même compte, ou dont une seule a un compte ici : aucune ambiguïté, il s'ouvre.
    @Test("Les cartes ne désignent qu'un seul compte ici (deux cartes sur le même, ou une seule qui en a un) : il s'ouvre")
    func oneAccountIsEnough() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])

        for accounts in [[key(0x11): mainnetAccount, key(0x22): mainnetAccount], [key(0x22): mainnetAccount]] {
            let resolver = FakeResolver()
            resolver.accounts = accounts
            let found = await CrossNetworkSignIn(
                session: session(), resolver: resolver, verifyOwner: Owner().verify, otherWallets: { _ in [other] }
            ).run()
            #expect(found == .opened(account: mainnetAccount))
        }
    }

    /// Les fichiers sont bien séparés par réseau : on ne lit jamais celui du réseau courant.
    @Test("Seuls les fichiers des autres réseaux sont lus, jamais celui du réseau courant")
    func onlyOtherNetworksAreRead() async {
        let session = session()
        var asked: [StellarNetwork] = []
        _ = await CrossNetworkSignIn(
            session: session, resolver: FakeResolver(), verifyOwner: Owner().verify,
            otherWallets: { network in asked.append(network); return [] }
        ).run()
        #expect(asked == [.testnet], "Le réseau courant, pour en exclure son propre fichier")
    }
}
