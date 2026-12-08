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
    private final class FakeResolver: CardResolving, @unchecked Sendable {
        var accounts: [String: String] = [:]
        var failing: Set<String> = []
        private(set) var asked: [String] = []

        func resolve(_ publicKey: ChipPublicKey, hint: String?) async throws -> CardResolution {
            asked.append(publicKey.hex)
            if failing.contains(publicKey.hex) { throw ChipError.timeout }
            guard let account = accounts[publicKey.hex] else { return .orphan(lastKnown: nil) }
            return .signIn(account: account, source: .pocket)
        }

        func state(of publicKey: ChipPublicKey) async throws -> CardState {
            throw ChipError.timeout
        }
    }

    private func session(_ wallet: LocalWallet = LocalWallet()) -> AppSession {
        AppSession(store: InMemoryLocalWalletStore(wallet), config: .testnet)
    }

    // MARK: Quelles cartes essayer

    @Test func knownCardsComeFromEveryAccountThePhoneRemembers() {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: mainnetAccount, cards: [card(0x11)])
        wallet.otherAccounts = [SavedAccount(address: testnetAccount, cards: [card(0x22)])]
        wallet.disconnectedAccounts = [SavedAccount(address: "CZZZ", cards: [card(0x33)])]

        let keys = CrossNetworkAccountFinder.knownCards(in: wallet).map(\.publicKey)
        #expect(keys == [key(0x11), key(0x22), key(0x33)], "Le compte affiché d'abord")
    }

    /// Une carte qui est dans deux comptes du même fichier n'est essayée qu'une fois.
    @Test func aCardListedTwiceIsOnlyTriedOnce() {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: mainnetAccount, cards: [card(0x11)])
        wallet.disconnectedAccounts = [SavedAccount(address: "CZZZ", cards: [card(0x11)])]
        #expect(CrossNetworkAccountFinder.knownCards(in: wallet).count == 1)
    }

    @Test func anEmptyWalletKnowsNoCard() {
        #expect(CrossNetworkAccountFinder.knownCards(in: LocalWallet()).isEmpty)
    }

    // MARK: Retrouver le compte

    /// Le cas qui compte : on arrive sur un réseau sans compte, une carte connue d'ailleurs en a un
    /// ici, et il s'ouvre — sans tap.
    @Test func aKnownCardOpensItsAccountOnTheNewNetwork() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11, name: "Ma carte", color: "banana")])

        let session = session()
        let resolver = FakeResolver()
        resolver.accounts[key(0x11)] = mainnetAccount

        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, otherWallets: { _ in [other] }
        ).run()

        #expect(found == .opened(account: mainnetAccount))
        #expect(session.wallet.account?.address == mainnetAccount)
        // La carte garde son nom et sa couleur : c'est le même objet dans la main.
        #expect(session.wallet.account?.cards.first?.name == "Ma carte")
        #expect(session.wallet.account?.cards.first?.color == "banana")
    }

    /// Aucune carte connue n'a de compte ici : rien ne s'ouvre, et l'accueil normal reste.
    @Test func noAccountHereLeavesOnboardingAlone() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11)])

        let session = session()
        let found = await CrossNetworkSignIn(
            session: session, resolver: FakeResolver(), otherWallets: { _ in [other] }
        ).run()

        guard case .noAccountYet(let cards) = found else { Issue.record("Attendu : pas encore de compte, reçu \(found)"); return }
        #expect(cards.count == 1, "La carte connue est rendue, pour pouvoir la nommer à l'écran")
        #expect(session.wallet.account == nil)
    }

    /// Une lecture qui échoue ne fait pas abandonner : la carte suivante est essayée.
    @Test func aFailedReadMovesOnToTheNextCard() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])

        let resolver = FakeResolver()
        resolver.failing = [key(0x11)]
        resolver.accounts[key(0x22)] = mainnetAccount

        let session = session()
        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, otherWallets: { _ in [other] }
        ).run()

        #expect(found == .opened(account: mainnetAccount))
        #expect(resolver.asked == [key(0x11), key(0x22)])
    }

    /// Un compte est déjà ouvert sur ce réseau : on ne touche à rien et on n'interroge pas la chaîne.
    @Test func anOpenAccountIsNeverReplaced() async {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: mainnetAccount, cards: [])
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11)])

        let resolver = FakeResolver()
        resolver.accounts[key(0x11)] = "CAUTRE"
        let session = session(wallet)
        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, otherWallets: { _ in [other] }
        ).run()

        #expect(found == .nothingKnown)
        #expect(session.wallet.account?.address == mainnetAccount)
        #expect(resolver.asked.isEmpty, "Aucune lecture inutile")
    }

    /// Le cas que Barth a soulevé : deux cartes réunies sur un compte du testnet peuvent très bien
    /// appartenir à **deux comptes différents** sur le mainnet, parce que le regroupement des cartes
    /// en compte est propre à chaque chaîne. En ouvrir un au hasard cacherait l'autre : on n'ouvre
    /// rien et on laisse la personne taper la carte qu'elle veut.
    @Test func cardsPointingToDifferentAccountsOpenNothing() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])

        let resolver = FakeResolver()
        resolver.accounts[key(0x11)] = mainnetAccount
        resolver.accounts[key(0x22)] = "CDIFFERENT"

        let session = session()
        let found = await CrossNetworkSignIn(
            session: session, resolver: resolver, otherWallets: { _ in [other] }
        ).run()

        guard case .several(let accounts, _) = found else { Issue.record("Attendu : plusieurs comptes, reçu \(found)"); return }
        #expect(accounts.count == 2, "Deux comptes possibles : on ne choisit pas à la place de la personne")
        #expect(session.wallet.account == nil)
        #expect(resolver.asked.count == 2, "Les deux cartes ont été interrogées, pas seulement la première")
    }

    /// Deux cartes qui, ici aussi, sont sur le même compte : aucune ambiguïté, il s'ouvre.
    @Test func twoCardsOnTheSameAccountOpenIt() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])

        let resolver = FakeResolver()
        resolver.accounts[key(0x11)] = mainnetAccount
        resolver.accounts[key(0x22)] = mainnetAccount

        let session = session()
        #expect(await CrossNetworkSignIn(
            session: session, resolver: resolver, otherWallets: { _ in [other] }
        ).run() == .opened(account: mainnetAccount))
    }

    /// Une seule des deux cartes a un compte ici : pas d'ambiguïté, il s'ouvre.
    @Test func oneCardWithAnAccountIsEnough() async {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])

        let resolver = FakeResolver()
        resolver.accounts[key(0x22)] = mainnetAccount

        let session = session()
        #expect(await CrossNetworkSignIn(
            session: session, resolver: resolver, otherWallets: { _ in [other] }
        ).run() == .opened(account: mainnetAccount))
    }

    // MARK: Le rappel des cartes absentes

    /// Raccorder une carte est une écriture signée, donc jamais automatique. Mais l'app sait dire
    /// qu'une carte connue d'ailleurs n'est pas sur ce compte.
    @Test func aCardKnownElsewhereIsReportedMissing() {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11, name: "Verte"), card(0x22, name: "Rouge")])
        let here = SavedAccount(address: mainnetAccount, cards: [card(0x11)])

        let missing = CrossNetworkAccountFinder.cardsMissingFromAccount(here, others: [other])
        #expect(missing.map(\.name) == ["Rouge"], "Seule celle qui n'est pas déjà là")
    }

    /// La casse de l'écriture d'une clé ne doit pas faire croire à une carte manquante.
    @Test func theSameCardInAnotherCaseIsNotMissing() {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11)])
        var upper = card(0x11)
        upper.publicKey = upper.publicKey.uppercased()
        let here = SavedAccount(address: mainnetAccount, cards: [upper])

        #expect(CrossNetworkAccountFinder.cardsMissingFromAccount(here, others: [other]).isEmpty)
    }

    @Test func noAccountMeansEveryKnownCardIsMissing() {
        var other = LocalWallet()
        other.account = SavedAccount(address: testnetAccount, cards: [card(0x11), card(0x22)])
        #expect(CrossNetworkAccountFinder.cardsMissingFromAccount(nil, others: [other]).count == 2)
    }

    /// Les fichiers sont bien séparés par réseau : on ne lit jamais celui du réseau courant.
    @Test func onlyOtherNetworksAreRead() async {
        let session = session()
        var asked: [StellarNetwork] = []
        _ = await CrossNetworkSignIn(
            session: session, resolver: FakeResolver(),
            otherWallets: { network in asked.append(network); return [] }
        ).run()
        #expect(asked == [.testnet], "Le réseau courant, pour en exclure son propre fichier")
    }
}
