import Foundation
import Testing
@testable import ChimpDAO

/// Onboarding, étape 2 : stockage local, indice « carte → compte » (`cardHint.ts`), session, aiguillage d'A2.
struct OnboardingFlowTests {
    private let accountA = "CAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private let accountB = "CBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
    private let card = SavedCard(publicKey: MockChipReader.secp256k1Key.hex, chip: "infineon2Go", tokenID: 7,
                                 pocket: "CPOCKET", name: nil, color: nil)

    // MARK: Indice carte → compte (withHint, cardHint.test.ts)

    @Test("Indice : le plus récent d'abord, une seule entrée par carte, et au-delà du plafond les plus anciens sont oubliés")
    func hintNewestFirstAndEviction() {
        let a = CardHint(key: "a", account: accountA, at: Date(timeIntervalSince1970: 1))
        let b = CardHint(key: "b", account: accountA, at: Date(timeIntervalSince1970: 2))
        let aAgain = CardHint(key: "a", account: accountB, at: Date(timeIntervalSince1970: 3))
        #expect(CardHint.adding(b, to: [a]) == [b, a])
        #expect(CardHint.adding(aAgain, to: [b, a]) == [aAgain, b])

        let old = (1...3).map { CardHint(key: "k\($0)", account: accountA, at: Date(timeIntervalSince1970: Double($0))) }
        let newest = CardHint(key: "new", account: accountB, at: Date(timeIntervalSince1970: 9))
        #expect(CardHint.adding(newest, to: old, maximum: 3) == [newest, old[0], old[1]])
    }

    // MARK: Stockage

    @Test("Fichier JSON : aller-retour, un fichier par réseau, fichier absent = portefeuille vide ; illisible ou d'une autre version : mis de côté, jamais écrasé, et l'app repart d'un état vide")
    func fileRoundTrip() throws {
        let directory = try temporaryDirectory()
        let store = try FileLocalWalletStore(network: .testnet, directory: directory)
        #expect(try store.load() == LocalWallet())
        #expect(store.fileURL.lastPathComponent == "wallet-testnet.json")
        let wallet = sampleWallet()
        try store.save(wallet)
        #expect(try store.load() == wallet)
        #expect(try FileLocalWalletStore(network: .mainnet, directory: directory).load() == LocalWallet())
        try store.erase()
        #expect(try store.load() == LocalWallet())

        try Data("not json".utf8).write(to: store.fileURL)
        #expect(try store.load() == LocalWallet())
        #expect(FileManager.default.fileExists(atPath: store.fileURL.appendingPathExtension("unreadable").path))

        var future = sampleWallet()
        future.version = 99
        try FileLocalWalletStore.encoder.encode(future).write(to: store.fileURL)
        #expect(try store.load() == LocalWallet())
    }

    /// `save` écrit avec ces options ; le simulateur n'applique pas la protection, l'attribut posé par iOS ne se vérifie
    /// que sur un iPhone.
    @Test("Écriture avec la protection de fichier d'iOS (NSFileProtectionComplete)")
    func fileProtectionOption() {
        #expect(FileLocalWalletStore.writingOptions.contains(.completeFileProtection))
        #expect(FileLocalWalletStore.writingOptions.contains(.atomic))
    }

    @Test("Fichier du wallet illisible au lancement (iPhone verrouillé) : ni onboarding ni écriture par-dessus ; relu de lui-même une fois au premier plan, jamais en boucle ; relu une fois lisible, le compte est là")
    func unreadableWalletAtLaunch() throws {
        let store = try FileLocalWalletStore(network: .testnet, directory: try temporaryDirectory())
        try AppSession(store: store, config: .testnet).signIn(account: accountA, card: card, at: Date(timeIntervalSince1970: 5))
        let saved = try Data(contentsOf: store.fileURL)
        let path = store.fileURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

        let locked = AppSession(store: store, config: .testnet)
        #expect(locked.loadError != nil)
        #expect(!locked.showsOnboarding, "Un compte ouvert ici remplacerait celui du fichier")
        #expect(throws: AppSession.SettingsError.walletUnreadable) {
            try locked.signIn(account: accountB, card: card, at: Date(timeIntervalSince1970: 6))
        }
        locked.markTourSeen()
        #expect(locked.retriesWhenActive, "Au premier plan, l'app relit d'elle-même")
        let stillLocked = AppSession(store: store, config: .testnet, isAutomaticRetry: true)
        #expect(stillLocked.loadError != nil && !stillLocked.retriesWhenActive, "La relecture qui échoue encore attend « Try again »")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(try Data(contentsOf: store.fileURL) == saved, "Rien n'a été écrit par-dessus")
        let unlocked = AppSession(store: store, config: .testnet)
        #expect(unlocked.loadError == nil && !unlocked.showsOnboarding && !unlocked.retriesWhenActive)
        #expect(unlocked.wallet.account?.address == accountA)
    }

    @Test("Aucun secret : le fichier ne contient que des champs publics (et prénom, nom de carte) — tout nouveau champ doit être relu")
    func noSecretFields() throws {
        let data = try FileLocalWalletStore.encoder.encode(sampleWallet())
        let keys = allKeys(in: try JSONSerialization.jsonObject(with: data))
        #expect(keys == [
            "version", "firstName", "tourSeen", "account", "cardHints", "disconnectedAccounts",
            "address", "cards", "publicKey", "chip", "tokenID", "pocket", "name", "color",
            "key", "at",
        ])
    }

    // MARK: Session

    @Test("signIn : compte et carte enregistrés, indice ajouté, compte ouvert ; le même compte garde le nom et la couleur déjà choisis ; écriture impossible : l'erreur remonte et rien ne change en mémoire")
    func sessionSignIn() throws {
        let store = InMemoryLocalWalletStore()
        let session = AppSession(store: store, config: .testnet)
        #expect(!session.hasAccount)
        try session.signIn(account: accountA, card: card, at: Date(timeIntervalSince1970: 5))
        #expect(session.hasAccount)
        #expect(store.wallet.account == SavedAccount(address: accountA, cards: [card]))
        #expect(store.wallet.cardHints == [CardHint(key: card.publicKey, account: accountA, at: Date(timeIntervalSince1970: 5))])
        #expect(store.wallet.hint(for: MockChipReader.secp256k1Key) == accountA)

        var named = card
        named.name = "Jungle"
        named.color = "jungle"
        let namedStore = InMemoryLocalWalletStore(LocalWallet(account: SavedAccount(address: accountA, cards: [named])))
        try AppSession(store: namedStore, config: .testnet).signIn(account: accountA, card: card)
        #expect(namedStore.wallet.account?.cards == [named])

        let failing = AppSession(store: FailingStore(), config: .testnet)
        #expect(throws: CocoaError.self) { try failing.signIn(account: accountA, card: card) }
        #expect(!failing.hasAccount)
    }

    // MARK: Aiguillage (A1, visite, A2)

    @Test("Premier lancement : la visite ; ensuite (vue ou passée) : directement la lecture")
    func tourOnlyOnce() {
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
        let model = makeOnboardingModel(session: session)
        model.start()
        #expect(model.path == [.tour])
        model.nextTourPage()
        model.nextTourPage()
        model.nextTourPage()
        #expect(model.tourPage == 3)
        model.nextTourPage()
        #expect(model.path == [.reading])
        #expect(session.wallet.tourSeen)
    }

    @Test("Carte neuve enregistrée → A3 « Fresh card » avec le numéro du NFT")
    func routesFreshCard() async {
        let model = await scanned(.fresh)
        guard case .choice(let choice) = model.path.last else { Issue.record("expected A3, got \(model.path)"); return }
        #expect(choice.kind == .fresh)
        #expect(choice.tokenID == 7)
        #expect(choice.pocketIsEmpty == true)
        #expect(model.readingState == .idle)
    }

    @Test("Carte lue, puis changement d'avis : retour à A1 depuis A3, et la création par passkey part d'un parcours propre")
    func cardThenPasskey() async {
        let model = await scanned(.fresh)
        model.backToWelcome()
        #expect(model.path.isEmpty)
        #expect(model.readingState == .idle)
        model.startWithoutCard()
        #expect(model.path == [.passkeyStart])
    }

    @Test("Carte orpheline → A3 variante « This card is yours »")
    func routesOrphan() async {
        let model = await scanned(.orphan)
        guard case .choice(let choice) = model.path.last else { Issue.record("expected A3"); return }
        #expect(choice.kind == .orphan(lastKnown: MockOnboardingService.memberAccount))
    }

    @Test("Carte non enregistrée, carte sans clé, puce inconnue → H3")
    func routesNotAChimpCard() async {
        #expect(await scanned(.notEnrolled).path.last == .notAChimpCard)
        #expect(await scanned(.fresh, reader: .noKey).path.last == .notAChimpCard)
        #expect(await scanned(.fresh, reader: .unknownChip).path.last == .notAChimpCard)
    }

    @Test("Carte déjà dans un compte (sans PIN) → « Welcome back! », puis compte ouvert sur le téléphone, sans rien signer")
    func routesMember() async throws {
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
        let model = await scanned(.member, session: session)
        #expect(model.path == [.reading, .welcomeBack])
        #expect(!session.hasAccount)
        let reconnect = try #require(model.reconnection)
        reconnect.firstName = "Léo"
        reconnect.cardName = "Jungle"
        model.finishWelcomeBack()
        #expect(session.wallet.account?.address == MockOnboardingService.memberAccount)
        #expect(session.wallet.account?.cards.first?.tokenID == 421)
    }

    @Test("Réseau : « unknown » ou panne → « Couldn't check this card », on reste sur A2 (jamais orpheline)")
    func routesNetworkProblems() async {
        for scenario in [MockOnboardingService.Scenario.unknown, .networkError] {
            let model = await scanned(scenario)
            #expect(model.path == [.reading])
            guard case .failed(let problem) = model.readingState else { Issue.record("expected a problem"); continue }
            #expect(problem.kind == .couldntCheck)
            #expect(!problem.technicalDetails.isEmpty)
        }
    }

    @Test("Aucune erreur avalée : les erreurs NFC remontent à l'écran (annulation = retour à l'attente, sans message)")
    func nfcErrorsSurface() async {
        let cancelled = await scanned(.fresh, reader: .cancelled)
        #expect(cancelled.readingState == .idle)
        let moved = await scanned(.fresh, reader: .cardRemoved)
        guard case .failed(let problem) = moved.readingState else { Issue.record("expected a problem"); return }
        #expect(problem.kind == .cardMoved)
        #expect(problem.technicalDetails.contains("Tag connection lost"))
    }

    @Test("L'indice mémorisé pour la carte est donné à la résolution")
    func passesHint() async {
        let key = MockChipReader.secp256k1Key.hex
        let store = InMemoryLocalWalletStore(LocalWallet(cardHints: [CardHint(key: key, account: accountB, at: .now)]))
        let service = RecordingService()
        let model = makeOnboardingModel(session: AppSession(store: store, config: .testnet), service: service)
        model.path = [.reading]
        await model.scan()
        #expect(service.hints == [accountB])
    }

    // MARK: Aides

    private func scanned(_ service: MockOnboardingService.Scenario, reader: MockChipReader.Scenario = .infineon,
                         session: AppSession? = nil) async -> OnboardingModel {
        let model = makeOnboardingModel(session: session ?? AppSession(store: InMemoryLocalWalletStore(), config: .testnet),
                                        reader: reader, service: MockOnboardingService(scenario: service, delay: .zero))
        model.path = [.reading]
        await model.scan()
        return model
    }

    private func sampleWallet() -> LocalWallet {
        var named = card
        named.name = "Jungle"
        named.color = "jungle"
        return LocalWallet(firstName: "Léo", tourSeen: true, account: SavedAccount(address: accountA, cards: [named]),
                           cardHints: [CardHint(key: card.publicKey, account: accountA, at: Date(timeIntervalSince1970: 1_700_000_000))],
                           disconnectedAccounts: [SavedAccount(address: accountB, cards: [named])])
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func allKeys(in object: Any) -> Set<String> {
        if let dictionary = object as? [String: Any] {
            return dictionary.reduce(into: Set(dictionary.keys)) { $0.formUnion(allKeys(in: $1.value)) }
        }
        if let array = object as? [Any] {
            return array.reduce(into: Set<String>()) { $0.formUnion(allKeys(in: $1)) }
        }
        return []
    }
}

/// L'onboarding sur des services factices sans attente : la carte lue, ce que la chaîne en dit, le signataire, et la
/// création (par défaut une fausse chaîne qui réussit).
func makeOnboardingModel(
    session: AppSession = AppSession(store: InMemoryLocalWalletStore(), config: .testnet),
    reader: MockChipReader.Scenario = .infineon,
    service: OnboardingService = MockOnboardingService(scenario: .fresh, delay: .zero),
    joinService: AddCardService? = nil,
    makeSetup: ((CardChoice) throws -> AccountSetupModel)? = nil
) -> OnboardingModel {
    OnboardingModel(
        session: session, reader: MockChipReader(scenario: reader, delay: .zero), service: service,
        signer: MockChipSigner(delay: .zero), joinService: joinService,
        makeSetup: makeSetup ?? {
            try AccountSetupModel(
                choice: $0, service: MockAccountSetupService(delay: .zero),
                creator: AccountCreator(chain: MockAccountCreationChain(delay: .zero)), signer: MockChipSigner(delay: .zero), session: nil
            )
        }
    )
}

private struct FailingStore: LocalWalletStore {
    func load() throws -> LocalWallet { LocalWallet() }
    func save(_ wallet: LocalWallet) throws { throw CocoaError(.fileWriteNoPermission) }
    func erase() throws {}
}

private final class RecordingService: OnboardingService {
    private(set) var hints: [String?] = []

    func inspect(_ card: ChipKeyInfo, hint: String?) async throws -> CardInspection {
        hints.append(hint)
        return CardInspection(card: card, resolution: .enrolled, tokenID: 7, pocket: nil, pocketIsEmpty: nil)
    }
}
