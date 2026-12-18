import Foundation
import Observation

/// Écrans qu'on peut pousser dans l'onboarding (A1 est la racine).
enum OnboardingRoute: Hashable {
    /// Visite guidée A1·1 à A1·4 (premier lancement seulement).
    case tour
    /// A2 : lecture de la carte.
    case reading
    /// A3 : carte neuve ou orpheline, que doit-elle faire ?
    case choice(CardChoice)
    /// H1 : carte neuve chargée d'argent (carte cadeau), mêmes choix qu'A3.
    case giftCard(CardChoice)
    /// H3 : pas une vraie carte ChimpDAO.
    case notAChimpCard
    /// Reconnexion d'une Infineon avec PIN : PIN, puis second tap (état dans `OnboardingModel.reconnection`).
    case reconnectPIN
    /// « Welcome back! » : prénom, nom et couleur de la carte, s'ils manquent sur ce téléphone.
    case welcomeBack
    /// Rejoindre un compte avec la carte lue en A2 (A4 → A5 → A6 → A8 → A9), état dans `OnboardingModel.join`.
    case join
    /// Création du compte (état dans `OnboardingModel.setup`) : A4, A5, A6, confirmation, code de déblocage,
    /// création en cours, A7.
    case yourName
    case nameYourCard
    case pickPIN
    case confirmCreate
    case unlockCode
    case creating
    case welcome
    /// Parcours sans carte : A1 → ce choix → prénom → création (états dans `OnboardingModel.passkey`).
    case passkeyStart
    case passkeyName
    case passkeyCreating
    /// Après A7, sur proposition : ajouter une passkey au Main qui vient de naître, signée par sa carte.
    case addPasskey
    #if CHIMP_ADMIN
    /// Répétition à blanc : vérifications (Debug et Admin).
    case setupCheck
    #endif
}

/// Ce qu'A3 montre de la carte lue.
struct CardChoice: Hashable {
    enum Kind: Hashable {
        /// Enregistrée, sa Pocket pointe vers elle-même : une carte neuve.
        case fresh
        /// Retirée d'un compte (`orphan`) : on peut repartir sur un nouveau compte, pas en rejoindre un.
        case orphan(lastKnown: String?)
    }

    let kind: Kind
    let card: ChipKeyInfo
    let tokenID: UInt32?
    let pocket: String?
    /// La Pocket est vide ; `nil` si on ne le sait pas.
    let pocketIsEmpty: Bool?
    /// Soldes de la Pocket (H1), `nil` si on ne les connaît pas.
    var pocketBalances: [AssetAmount]? = nil
}

extension ChipKeyInfo: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(publicKey)
    }
}

/// Un problème pendant A2, avec le message de Chimpy et les détails techniques pour le support
/// (règle d'affichage du 2026-09-29). Les erreurs NFC ne sont jamais avalées : elles arrivent ici.
struct OnboardingProblem: Equatable {
    enum Kind: Equatable {
        /// Ce téléphone ne lit pas le NFC.
        case nfcUnavailable
        /// Limite de 60 s d'iOS.
        case timeout
        /// Carte retirée trop tôt, liaison perdue.
        case cardMoved
        /// Plusieurs cartes dans le champ.
        case multipleCards
        /// Carte lue, mais la vérification en ligne n'a pas abouti (réseau, `unknown`) : re-taper.
        case couldntCheck
        /// Autre erreur de lecture.
        case readFailed
        /// Au tap d'A6, ce n'est pas la carte lue en A2.
        case wrongCard
        /// « + Add an account » (I6) : la carte n'est dans aucun compte (neuve ou orpheline).
        case notInAnAccount
        /// « + Add an account » (I6) : la carte est dans le compte déjà affiché.
        case alreadyOpen
        /// Carte DUOX sur un réseau qui ne les accepte pas encore (revue de sécurité F1) : rien n'a été envoyé.
        case duoxNotSupported
        /// La carte est liée à un compte dont le code n'est pas celui d'un compte ChimpDAO : refusé, rien n'est ouvert.
        case unrecognisedAccount
        /// Carte à PIN qui n'en a pas : elle ne signe rien avant d'en recevoir un (« Change PIN »).
        case noPIN
    }

    /// Une DUOX refusée sur ce réseau (`NetworkFeatures.duoxCards`), sinon `nil`.
    static func refusingDuox(_ card: ChipKeyInfo, on config: ChimpNetworkConfig) -> OnboardingProblem? {
        guard card.kind == .duox, !config.features.duoxCards else { return nil }
        return OnboardingProblem(
            kind: .duoxNotSupported,
            technicalDetails: "DUOX cards are refused on \(config.network.rawValue) until security finding F1 is fixed."
        )
    }

    let kind: Kind
    let technicalDetails: String
}

/// ViewModel de l'onboarding (A1, visite, A2, A3, H3). Ne fait aucune crypto : il appelle `ChipReader` (lecture de la
/// carte), `OnboardingService` (réseau) et `AppSession` (ce que le téléphone retient).
@Observable
final class OnboardingModel {
    enum ReadingState: Equatable {
        /// En attente d'un « Scan my card ».
        case idle
        /// Feuille NFC ouverte.
        case scanning
        /// Carte lue, vérification en ligne.
        case checking
        case failed(OnboardingProblem)
    }

    var path: [OnboardingRoute] = []
    private(set) var readingState: ReadingState = .idle
    /// Page courante de la visite guidée (0 à 3).
    var tourPage = 0

    /// Création du compte en cours (A4 à A7), `nil` avant « Start a new account ».
    private(set) var setup: AccountSetupModel?
    /// Reconnexion d'une carte déjà liée à un compte (PIN, « Welcome back! »), `nil` sinon.
    private(set) var reconnection: ReconnectModel?
    /// Rejoindre un compte (A3 « Join an account I already have »), `nil` sinon.
    private(set) var join: AddCardModel?
    /// Parcours sans carte (« I don't have a card yet »), `nil` tant qu'il n'est pas commencé.
    private(set) var passkey: PasskeyOnboardingModel?
    /// Ce que la recherche des cartes connues d'un autre réseau a conclu, `nil` tant qu'elle n'a pas eu lieu.
    private(set) var crossNetwork: CrossNetworkOutcome?
    /// Lus une fois à l'ouverture de l'écran (`setPasskeyAvailability`). Un compte à passkey peut-il exister ici ? Tant
    /// que c'est faux, les liens « sans carte » restent cachés plutôt que montrés puis refusés — ceux de l'accueil comme
    /// celui de « + Add an account ».
    private(set) var networkHasPasskeyAccounts = false
    /// Une naissance sans carte serait-elle permise par cette version de l'app ?
    private(set) var canCreateWithoutCard = false

    /// D'où vient le parcours.
    enum Mode: Equatable {
        /// Onboarding : A1 à la racine, aucun compte ouvert.
        case onboarding
        /// « + Add an account · tap one of its cards » (I6) : A2 à la racine, par-dessus le compte affiché. Seule la
        /// reconnexion d'une carte déjà dans un compte est proposée (PIN d'une Infineon, puis « Welcome back! »).
        case addAccount
    }

    let mode: Mode
    private let session: AppSession
    private let reader: ChipReader
    private let service: OnboardingService
    /// Vérification du PIN à la reconnexion (second tap).
    private let signer: ChipSigner
    private let makeSetup: (CardChoice) throws -> AccountSetupModel
    /// La feuille des passkeys. `SystemPasskeyAuthenticator` dans l'app, un faux dans les tests —
    /// comme chaque service de `Core/`, pour que les écrans tournent sans vraie passkey.
    private let passkeyAuthenticator: any PasskeyAuthenticator
    /// Chaîne de l'ajout d'une carte ; `nil` : « Join » reste grisé (« Coming soon »).
    private let joinService: AddCardService?
    /// Prix en dollars des soldes d'une carte cadeau (H1) ; `nil` : montants par actif.
    let oracle: PriceOracle?

    init(
        session: AppSession,
        reader: ChipReader,
        service: OnboardingService,
        signer: ChipSigner,
        joinService: AddCardService? = nil,
        oracle: PriceOracle? = nil,
        mode: Mode = .onboarding,
        passkeyAuthenticator: any PasskeyAuthenticator = SystemPasskeyAuthenticator(),
        makeSetup: @escaping (CardChoice) throws -> AccountSetupModel
    ) {
        self.mode = mode
        self.passkeyAuthenticator = passkeyAuthenticator
        self.oracle = oracle
        self.session = session
        self.reader = reader
        self.service = service
        self.signer = signer
        self.joinService = joinService
        self.makeSetup = makeSetup
    }

    // MARK: A3 · Rejoindre un compte

    var canJoin: Bool { joinService != nil }

    /// « Join an account I already have » (carte neuve) : la nouvelle carte d'abord (prénom, nom, couleur, PIN), puis une
    /// carte du compte (A8) ; le compte s'ouvre sur ce téléphone après confirmation sur la chaîne (A9).
    func startJoin(with choice: CardChoice) {
        guard let joinService, case .fresh = choice.kind else { return }
        join = AddCardModel(
            entry: .join, session: session, reader: reader, signer: signer, service: joinService,
            newCard: choice.card, tokenID: choice.tokenID
        )
        path.append(.join)
    }

    /// Sortie du parcours « rejoindre » sans l'avoir fini : retour à A3.
    func leaveJoin() {
        guard path.last == .join else { return }
        path.removeLast()
        join = nil
    }

    static let tourPageCount = 4

    /// H2 · « Look who's back! » : ce téléphone a déjà ouvert un compte, fermé depuis par « Disconnect this phone ».
    var isReturning: Bool { mode == .onboarding && session.wallet.disconnectedAccounts?.isEmpty == false }

    var isBusy: Bool { readingState == .scanning || readingState == .checking }

    // MARK: A1 et visite guidée

    /// « Let's start » : la visite au premier lancement, sinon directement la lecture de la carte.
    func start() {
        if session.wallet.tourSeen {
            openReading()
        } else {
            tourPage = 0
            path = [.tour]
        }
    }

    /// « Next » de la visite ; à la dernière page, « Tap my card ».
    func nextTourPage() {
        if tourPage < Self.tourPageCount - 1 {
            tourPage += 1
        } else {
            finishTour()
        }
    }

    /// « Skip » ou « Tap my card » : la visite ne sera plus proposée, on passe à la lecture.
    func finishTour() {
        session.markTourSeen()
        openReading()
    }

    // MARK: A2

    /// Ouvre A2 et lance tout de suite la lecture (la feuille NFC d'iOS s'affiche par-dessus).
    /// A2 remplace la visite dans la pile : « retour » ramène à A1.
    func openReading() {
        readingState = .idle
        reconnection = nil
        path = readingPath
        Task { await scan() }
    }

    /// Pile où A2 est au sommet : poussé depuis A1 (onboarding), à la racine pour « + Add an account ».
    private var readingPath: [OnboardingRoute] { mode == .addAccount ? [] : [.reading] }

    /// Lit la carte, puis demande au réseau qui elle est (lecture seule, rien n'est signé ni payé).
    func scan() async {
        guard !isBusy else { return }
        // Un seul message à la fois : un refus de passkey ne survit pas au geste suivant.
        passkey?.dismissFailure()
        readingState = .scanning
        let card: ChipKeyInfo
        do {
            card = try await reader.readKey()
        } catch ChipError.cancelled {
            readingState = .idle
            return
        } catch let error as ChipError {
            handle(error)
            return
        } catch {
            readingState = .failed(OnboardingProblem(kind: .readFailed, technicalDetails: error.technicalDetails))
            return
        }

        if let problem = OnboardingProblem.refusingDuox(card, on: session.config) {
            readingState = .failed(problem)
            return
        }
        readingState = .checking
        do {
            let inspection = try await service.inspect(card, hint: session.wallet.hint(for: card.publicKey))
            try route(inspection)
        } catch {
            readingState = .failed(OnboardingProblem(kind: .couldntCheck, technicalDetails: error.technicalDetails))
        }
    }

    /// H3 « Try another card » : retour à A2 et nouvelle lecture.
    func tryAnotherCard() {
        openReading()
    }

    /// « Cancel » d'A2, retour d'A3 : rien n'est encore créé, on revient à A1, où la carte et la passkey sont proposées
    /// côte à côte. Changer d'avis sur la carte ne demande pas de remonter écran par écran.
    func backToWelcome() {
        readingState = .idle
        path = []
    }

    private func route(_ inspection: CardInspection) throws {
        if mode == .addAccount { return try routeAddedAccount(inspection) }
        switch inspection.resolution {
        case .enrolled:
            readingState = .idle
            // Une carte neuve qui arrive avec de l'argent sur son wallet : H1 (« Somebody likes you! »), sinon A3.
            path.append(inspection.isLoadedGiftCard ? .giftCard(choice(.fresh, inspection)) : .choice(choice(.fresh, inspection)))
        case .orphan(let lastKnown):
            readingState = .idle
            path.append(.choice(choice(.orphan(lastKnown: lastKnown), inspection)))
        case .newCard:
            readingState = .idle
            path.append(.notAChimpCard)
        case .unknown(let detail):
            readingState = .failed(OnboardingProblem(kind: .couldntCheck, technicalDetails: detail))
        case .unrecognised(let account):
            readingState = .failed(OnboardingProblem(kind: .unrecognisedAccount, technicalDetails: "the card's wallet names \(account), whose code is not a ChimpDAO account"))
        case .signIn(let account, _):
            // Carte déjà dans un compte : PIN d'une Infineon, puis « Welcome back! » si besoin, puis le Wallet.
            readingState = .idle
            let reconnect = ReconnectModel(account: account, inspection: inspection, session: session, signer: signer)
            reconnect.startScan = { [weak self] in await self?.scanForReconnection() }
            reconnection = reconnect
            if reconnect.needsPIN {
                path.append(.reconnectPIN)
            } else {
                try continueReconnection()
            }
        }
    }

    /// « + Add an account » (I6) : seule une carte déjà dans un compte ouvre ce compte. Un compte déjà ouvert sur ce
    /// téléphone s'affiche directement ; sinon, la reconnexion habituelle (PIN d'une Infineon, « Welcome back! »).
    private func routeAddedAccount(_ inspection: CardInspection) throws {
        switch inspection.resolution {
        case .signIn(let account, _):
            if session.wallet.account?.address == account {
                readingState = .failed(OnboardingProblem(kind: .alreadyOpen, technicalDetails: "signIn \(account): already open"))
                return
            }
            if session.wallet.otherAccount(account) != nil {
                readingState = .idle
                try session.switchAccount(to: account)
                return
            }
            readingState = .idle
            let reconnect = ReconnectModel(account: account, inspection: inspection, session: session, signer: signer)
            reconnect.startScan = { [weak self] in await self?.scanForReconnection() }
            reconnection = reconnect
            if reconnect.needsPIN {
                path.append(.reconnectPIN)
            } else {
                try continueReconnection()
            }
        case .enrolled:
            readingState = .failed(OnboardingProblem(kind: .notInAnAccount, technicalDetails: "resolution: enrolled, no account"))
        case .orphan(let lastKnown):
            readingState = .failed(OnboardingProblem(
                kind: .notInAnAccount, technicalDetails: "resolution: orphan, last known \(lastKnown ?? "none")"
            ))
        case .newCard:
            readingState = .idle
            path.append(.notAChimpCard)
        case .unknown(let detail):
            readingState = .failed(OnboardingProblem(kind: .couldntCheck, technicalDetails: detail))
        case .unrecognised(let account):
            readingState = .failed(OnboardingProblem(kind: .unrecognisedAccount, technicalDetails: "the card's wallet names \(account), whose code is not a ChimpDAO account"))
        }
    }

    // MARK: Reconnexion

    /// « Scan my card » de la feuille du tap (PIN saisi) : la carte vérifie le PIN, puis on continue.
    func scanForReconnection() async {
        guard let reconnection, await reconnection.scan() else { return }
        do {
            try continueReconnection()
        } catch {
            // L'enregistrement a échoué : « Welcome back! » l'affiche et permet de réessayer.
            replaceLast(with: .welcomeBack)
        }
    }

    /// PIN vérifié (ou pas de PIN) : « Welcome back! » si le téléphone ne connaît pas les noms, sinon le compte s'ouvre.
    private func continueReconnection() throws {
        guard let reconnection, reconnection.isPINVerified else { return }
        if reconnection.needsWelcomeBack {
            replaceLast(with: .welcomeBack)
        } else {
            try reconnection.save()
        }
    }

    /// « Let's swing » de « Welcome back! » : le compte s'ouvre sur ce téléphone (le Wallet remplace l'onboarding).
    func finishWelcomeBack() {
        try? reconnection?.save()
    }

    /// Retour depuis la reconnexion : A2, prêt pour un nouveau tap (rien n'a été enregistré).
    func cancelReconnection() {
        reconnection = nil
        readingState = .idle
        path = readingPath
    }

    /// L'écran du PIN (vérifié) ne doit plus être accessible : « Welcome back! » le remplace dans la pile.
    private func replaceLast(with route: OnboardingRoute) {
        if path.last == .reconnectPIN { path.removeLast() }
        if path.last != route { path.append(route) }
    }

    private func choice(_ kind: CardChoice.Kind, _ inspection: CardInspection) -> CardChoice {
        CardChoice(
            kind: kind, card: inspection.card, tokenID: inspection.tokenID, pocket: inspection.pocket,
            pocketIsEmpty: inspection.pocketIsEmpty, pocketBalances: inspection.pocketBalances
        )
    }

    /// Carte sans clé, puce inconnue ou tag qui n'est pas une carte : ce n'est pas une carte ChimpDAO (H3).
    private func handle(_ error: ChipError) {
        switch error {
        case .noKey, .unknownChip, .unsupportedTag:
            readingState = .idle
            path.append(.notAChimpCard)
        case .nfcUnavailable:
            readingState = .failed(OnboardingProblem(kind: .nfcUnavailable, technicalDetails: error.technicalDetails))
        case .timeout:
            readingState = .failed(OnboardingProblem(kind: .timeout, technicalDetails: error.technicalDetails))
        case .transport, .sessionFailed:
            readingState = .failed(OnboardingProblem(kind: .cardMoved, technicalDetails: error.technicalDetails))
        case .multipleTags:
            readingState = .failed(OnboardingProblem(kind: .multipleCards, technicalDetails: error.technicalDetails))
        default:
            readingState = .failed(OnboardingProblem(kind: .readFailed, technicalDetails: error.technicalDetails))
        }
    }

    // MARK: A3

    // MARK: A4 à A7

    /// « Start a new account » : une nouvelle cérémonie pour la carte lue en A2.
    func startNewAccount(with choice: CardChoice) {
        guard let model = try? makeSetup(choice) else { return }
        model.startScan = { [weak self] in await self?.scanForSetup() }
        setup = model
        path.append(.yourName)
    }

    func continueFromName() {
        guard setup?.canContinueFromName == true else { return }
        path.append(.nameYourCard)
    }

    /// Après le nom de la carte : la confirmation (« Create your account? »), **avant** le PIN, pour que la fin du PIN
    /// puisse ouvrir la fenêtre NFC d'iOS sans écran de plus (demande de Barth du 2026-11-04).
    func continueFromCard() {
        guard setup?.canContinueFromCard == true else { return }
        path.append(.confirmCreate)
    }

    /// « Create my account » (ou la répétition, en Debug et Admin) : le PIN, dont la fin lance le tap tout seul. Carte
    /// sans PIN, ou PIN déjà prêt : le tap, tout de suite.
    func confirmCreate(_ mode: AccountSetupModel.RunMode) {
        guard let setup, !setup.isBusy else { return }
        setup.choose(mode)
        guard setup.needsFees else { return continueToTap(setup, mode: mode) }
        setup.feeWait = Task {
            // « Back » a pu arrêter l'attente juste quand elle aboutissait : rien ne s'ouvre sur un écran quitté.
            guard await setup.prepareFees(), !Task.isCancelled else { return }
            continueToTap(setup, mode: mode)
        }
    }

    private func continueToTap(_ setup: AccountSetupModel, mode: AccountSetupModel.RunMode) {
        if setup.canFinish {
            setup.openTapSheet(mode)
        } else {
            // Une saisie laissée en route (retour depuis le PIN) repart du début.
            setup.restartPIN()
            path.append(.pickPIN)
        }
    }

    /// A6 « Hold your … card to finish » (PIN prêt, après un tap annulé ou raté) : nouveau tap.
    func continueFromPIN() {
        guard let setup, setup.canFinish else { return }
        setup.openTapSheet(setup.runMode)
    }

    /// Le tap (automatique, ou « Scan my card » de la feuille, sur A6 ou la confirmation).
    func scanForSetup() async {
        guard let setup else { return }
        do {
            switch await setup.scan() {
            case .signed:
                if setup.isRehearsal {
                    #if CHIMP_ADMIN
                    path.append(setup.pinMode == .choose ? .unlockCode : .setupCheck)
                    #endif
                } else {
                    path.append(setup.unlockCode != nil || setup.unlockCodeLost ? .unlockCode : .creating)
                    // Création lancée tout de suite, même pendant l'écran du code : la signature ne vaut que ~10 min.
                    Task { await setup.create() }
                }
            case .pinSetOnly:
                // Le PIN est sur la carte : le PUK d'abord, puis retour à la confirmation pour un nouveau tap.
                path.append(.unlockCode)
            case .wrongPIN:
                popTo(.pickPIN)
            case .failed:
                break
            }
        }
    }

    /// « I wrote it down » : le code est effacé, puis on continue selon ce qui s'est passé au tap.
    func acknowledgeUnlockCode() {
        guard let setup else { return }
        setup.acknowledgeUnlockCode()
        guard path.last == .unlockCode else { return }
        path.removeLast()
        #if CHIMP_ADMIN
        if setup.isRehearsal {
            path.append(.setupCheck)
            return
        }
        #endif
        switch setup.phase {
        case .editing:
            // PIN défini mais signature ratée : on reste sur la confirmation pour refaire le tap.
            break
        default:
            path.append(.creating)
        }
    }

    /// Compte créé et enregistré : A7.
    func continueAfterCreation() {
        guard setup?.createdResult != nil, path.last == .creating else { return }
        path.append(.welcome)
    }

    /// Échec qui demande un nouveau tap : retour à A6 (PIN redemandé s'il a été effacé), ou à la confirmation pour une carte
    /// sans PIN.
    func newTapAfterFailure() {
        guard let setup else { return }
        setup.prepareNewTap()
        // La feuille du tap est sur A6, ou sur la confirmation pour une carte sans PIN.
        popTo(setup.pinMode == .none ? .confirmCreate : .pickPIN)
    }

    /// Tout reprendre depuis A1 (un nouveau tap relira la carte ; les étapes déjà faites sur la chaîne seront sautées).
    func startOver() {
        setup = nil
        readingState = .idle
        path = []
    }

    /// Le parcours « Add a passkey too » d'A7, quand il est ouvert.
    private(set) var addPasskey: PasskeyChangeModel?

    /// A7 propose d'ajouter une passkey là où le Main vient de naître sur le code qui les connaît : la flotte publie la
    /// tête du compte (`canCreateWithoutCard`, la même barrière que la création sans carte). Pas dans la répétition.
    var offersPasskey: Bool {
        canCreateWithoutCard && setup?.isRehearsal == false && setup?.createdResult != nil
    }

    func startAddPasskey() {
        guard offersPasskey, let account = setup?.createdResult?.account else { return }
        addPasskey = PasskeyChangeModel.live(mode: .add, account: account, session: session)
        path.append(.addPasskey)
    }

    /// Passkey ajoutée : le Wallet. Retour depuis la revue : A7, rien n'a changé.
    func leaveAddPasskey(added: Bool) {
        if added {
            finishSetup()
        } else {
            back()
            addPasskey = nil
        }
    }

    /// A7 « Let's swing » : vraie création → le Wallet ; répétition → retour à A1, rien n'est enregistré.
    func finishSetup() {
        if setup?.isRehearsal == true {
            finishRehearsal()
        } else {
            session.finishOnboarding()
        }
    }

    /// Fin de la répétition : rien n'a été créé, retour à A1. Rien n'est enregistré sur le téléphone.
    func finishRehearsal() {
        setup = nil
        readingState = .idle
        path = []
    }

    #if CHIMP_ADMIN
    func continueAfterCheck() {
        guard setup?.report != nil else { return }
        path.append(.welcome)
    }
    #endif

    /// Retour d'un écran de la création.
    func back() {
        guard !path.isEmpty else { return }
        path.removeLast()
    }

    // MARK: Sans carte (§5.8 et §5.9)

    /// Lit la flotte pour savoir si les comptes sans carte ont un sens sur ce réseau — en créer un
    /// comme en rouvrir un. Silencieux : une lecture ratée laisse simplement le lien caché.
    func refreshPasskeyAvailability() async {
        guard let fleet = try? await FleetClient.readFleet(ChainFleetReader(SorobanClient(config: session.config))) else { return }
        setPasskeyAvailability(fleet)
    }

    /// Deux barrières : la création demande la tête du code livré avec l'app ; la connexion, seulement que la flotte
    /// publie une tête de compte, car elle ne signe aucun code. Une app en retard sur la chaîne rouvre encore un compte.
    func setPasskeyAvailability(_ fleet: Fleet) {
        networkHasPasskeyAccounts = fleet.account.head != nil
        canCreateWithoutCard = PasskeyAvailability.canCreate(fleet: fleet, published: session.config.contracts.accountCode)
    }

    /// Arrivée sur un réseau où ce téléphone n'a pas de compte : essayer les cartes qu'il connaît d'un
    /// autre réseau, et ouvrir le compte de la première qui en a un ici, une fois le propriétaire de
    /// l'iPhone vérifié (`verifyOwner`). Silencieux — sans résultat, l'accueil normal reste.
    ///
    /// C'est la réponse au « je veux garder mon compte en changeant de réseau » : l'adresse ne peut pas
    /// être la même (voir ``CrossNetworkAccountFinder``), mais la carte, elle, l'est.
    func findAccountFromKnownCards(verifyOwner: @escaping @MainActor () async -> Bool) async {
        guard mode == .onboarding, session.wallet.account == nil else { return }
        crossNetwork = await CrossNetworkSignIn(
            session: session, resolver: ChainCardResolver(config: session.config), verifyOwner: verifyOwner
        ).run()
    }

    /// Ce que l'accueil dit à l'arrivée sur un réseau, quand ce téléphone connaît des cartes d'ailleurs.
    /// `nil` : l'accueil normal.
    var crossNetworkNote: CrossNetworkNote? {
        guard let crossNetwork else { return nil }
        let network = session.network.displayName
        switch crossNetwork {
        case .nothingKnown, .opened:
            return nil
        case .found(_, let card):
            return CrossNetworkNote(
                title: String(localized: "Your account on \(network) is here"),
                detail: String(localized: "Tap \(Self.name(of: card)) to open it.")
            )
        case .noAccountYet(let cards):
            return CrossNetworkNote(
                title: String(localized: "No account on \(network) yet"),
                detail: cards.count == 1
                    ? String(localized: "Tap \(Self.name(of: cards[0])) to create one. Your other network is untouched.")
                    : String(localized: "Tap one of your cards to create one. Your other network is untouched.")
            )
        case .several(let accounts, _):
            return CrossNetworkNote(
                title: String(localized: "Your cards are on \(accounts.count) different accounts here"),
                detail: String(localized: "Tap the card whose account you want to open.")
            )
        }
    }

    private static func name(of card: SavedCard) -> String {
        card.name ?? String(localized: "your card")
    }

    // MARK: Sans carte, depuis « + Add an account » (I6)

    /// La connexion par passkey est-elle proposée à côté du tap ?
    ///
    /// Cartes et passkeys sont des **pairs** (§5.11) : un compte ouvert par passkey doit pouvoir se
    /// rouvrir ici, sinon la seule façon d'y revenir serait d'avoir une carte — ce qui ferait de la
    /// carte l'entrée « normale ».
    ///
    /// Une passkey ne peut exister sur un réseau que si un compte a pu y naître : là où la flotte ne
    /// publie pas de code de compte, il n'y a aucun compte à passkey à rouvrir, donc le lien reste caché
    /// plutôt que montré puis refusé.
    var canSignInWithPasskey: Bool {
        Self.offersPasskeySignIn(mode: mode, networkHasPasskeyAccounts: networkHasPasskeyAccounts)
    }

    /// La décision, sans réseau ni écran. Dans l'onboarding la passkey a ses propres écrans
    /// (« I don't have a card yet », puis « I already have one ») : A2 n'a pas à la proposer deux fois.
    static func offersPasskeySignIn(mode: Mode, networkHasPasskeyAccounts: Bool) -> Bool {
        mode == .addAccount && networkHasPasskeyAccounts
    }

    /// « Use a passkey instead » : la personne choisit sa passkey, la chaîne dit quel compte elle
    /// ouvre, et ce compte s'ouvre sur ce téléphone (le Wallet remplace ce parcours).
    func signInWithPasskey() async {
        guard canSignInWithPasskey else { return }
        let model = passkey ?? PasskeyOnboardingModel(session: session, authenticator: passkeyAuthenticator)
        // Ici, la passkey du compte déjà affiché est un refus à expliquer, pas un rechargement muet.
        model.refusesCurrentAccount = true
        passkey = model
        await model.signIn()
    }

    /// « I don't have a card yet ».
    func startWithoutCard() {
        passkey = passkey ?? PasskeyOnboardingModel(session: session, authenticator: passkeyAuthenticator)
        path.append(.passkeyStart)
    }

    func continueToPasskeyName() {
        path.append(.passkeyName)
    }

    func continueFromPasskeyName() {
        path.append(.passkeyCreating)
    }

    /// Repartir du choix après un échec : la note de reprise, elle, reste — une passkey déjà créée
    /// n'est jamais abandonnée.
    func startPasskeyOver() {
        passkey?.dismissFailure()
        path = [.passkeyStart]
    }

    private func popTo(_ route: OnboardingRoute) {
        guard let index = path.lastIndex(of: route) else { return }
        path = Array(path[...index])
    }

}
