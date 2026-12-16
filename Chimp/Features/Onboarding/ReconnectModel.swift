import Foundation
import Observation

/// Reconnexion d'une carte déjà liée à un compte, sur un téléphone qui ne connaît pas (ou plus) ce compte
/// (décisions de Barth du 2026-09-29) :
/// - **Infineon avec PIN** : le PIN est demandé, puis un second tap de **la même carte** le fait vérifier par la puce
///   (VERIFY PIN, `ChipSigner.verifyPIN`). Rien n'est signé ni payé.
/// - **DUOX** (pas de PIN) ou Infineon sans PIN : le tap d'A2 suffit, comme `resolveAccountForCard` du terminal.
/// - Puis **« Welcome back! »** si le prénom, le nom ou la couleur de la carte manquent sur ce téléphone.
///
/// Le compte n'est enregistré sur le téléphone (`AppSession.signIn`) qu'à la toute fin : tant que ce n'est pas fait,
/// l'onboarding reste affiché. Ne fait aucune crypto : il appelle `ChipSigner` et `AppSession`.
@Observable
final class ReconnectModel {
    let account: String
    let card: ChipKeyInfo
    let tokenID: UInt32?
    let pocket: String?

    /// Infineon dont le SELECT d'A2 a dit « PIN actif » : le PIN est vérifié par la carte avant d'ouvrir le compte.
    let needsPIN: Bool
    /// Le PIN a été accepté par la carte (ou il n'y en avait pas à vérifier).
    private(set) var isPINVerified: Bool

    // MARK: PIN

    /// Chiffres en cours de saisie (liés au pavé). Jamais enregistrés ni journalisés.
    var pinEntry = ""
    var pinState: ChimpPinState = .entering
    /// PIN complet, gardé en mémoire le temps du tap seulement.
    private var pin: String?
    var isShowingTapSheet = false
    /// Ce que lance le tap automatique (`OnboardingModel.scanForReconnection` : VERIFY PIN, puis la navigation).
    var startScan: (() async -> Void)?
    /// Scans lancés : le scan automatique n'a lieu que si aucun n'a démarré pendant sa courte pause.
    private(set) var scanAttempts = 0
    private(set) var isScanning = false
    /// Tap raté (NFC, autre carte) : message dans la feuille du tap, le PIN reste en mémoire pour retaper.
    private(set) var tapProblem: OnboardingProblem?

    // MARK: Welcome back!

    var firstName: String
    var cardName: String
    var cardColor: ChimpCardColor
    /// La carte s’affichera avec le dessin de son NFT au lieu de sa couleur (choix local, comme la couleur) ; le dessin
    /// par défaut (demande du 2026-12-16), la couleur restant celle d’une carte sans dessin.
    var usesCardDesign = true
    /// Ce que « Welcome back! » demande : seulement ce qui manque sur ce téléphone.
    let asksFirstName: Bool
    let asksCard: Bool
    /// L'enregistrement sur le téléphone a échoué (texte technique).
    private(set) var saveError: String?

    private let session: AppSession
    private let signer: ChipSigner

    init(account: String, inspection: CardInspection, session: AppSession, signer: ChipSigner) {
        self.account = account
        card = inspection.card
        tokenID = inspection.tokenID
        pocket = inspection.pocket
        self.session = session
        self.signer = signer
        needsPIN = inspection.card.kind == .infineon2Go && inspection.card.pinActive
        isPINVerified = !needsPIN
        // Ce que le téléphone sait déjà : le prénom, et le nom et la couleur de la carte, enregistrés pour ce compte (ouvert,
        // autre compte ouvert, ou fermé par « Disconnect this phone »).
        let known = session.wallet.knownAccount(account)
        let saved = known?.cards.first { $0.publicKey == inspection.card.publicKey.hex }
        let knownColor = saved?.color.flatMap(ChimpCardColor.init(rawValue:))
        let knownFirstName = session.wallet.firstName(for: account)
        firstName = knownFirstName ?? ""
        cardName = saved?.name ?? ""
        cardColor = knownColor ?? .jungle
        asksFirstName = knownFirstName == nil
        asksCard = saved?.name == nil || knownColor == nil
    }

    static let pinLength = AccountSetupModel.pinLength

    // MARK: Qui d'autre signe

    /// Un compte que ce téléphone ne connaît pas : combien d'autres cartes et de passkeys peuvent le dépenser, dit avant
    /// de l'ouvrir (revue de sécurité S-2 : on peut ajouter une carte à son compte sans qu'elle le demande). `nil` tant
    /// que ce n'est pas lu, ou pour un compte déjà connu.
    private(set) var otherSigners: (cards: Int, passkeys: Int)?
    /// La liste n'a pas pu être lue : on le dit plutôt que de se taire.
    private(set) var otherSignersUnread = false

    /// L'avertissement est tranché : lu, en échec (la bannière le dit), ou sans objet pour un compte déjà connu. Le
    /// bouton « Let's swing » attend, pour qu'on n'ouvre pas le compte avant de savoir qui d'autre le dépense.
    var signersSettled: Bool { otherSigners != nil || otherSignersUnread || session.wallet.knownAccount(account) != nil }

    func loadOtherSigners() async {
        guard session.wallet.knownAccount(account) == nil else { return }
        let config = session.config
        let accounts = ChimpAccountClient(client: SorobanClient(config: config), config: config)
        guard let cards = try? await accounts.cards(account: account, source: config.readAccount()),
              let passkeys = try? await accounts.passkeys(account: account, source: config.readAccount()) else {
            otherSignersUnread = true
            return
        }
        otherSigners = (cards.count - 1, passkeys.count)
    }

    /// Numéro affiché (« 0007 »).
    var cardNumber: String {
        tokenID.map { String(format: "%04u", $0) } ?? "····"
    }

    // MARK: PIN puis tap

    /// Le pavé a reçu 4 chiffres : la feuille du tap s'ouvre et le scan démarre tout seul (`AutoScan`) ; le PIN part à la
    /// carte pendant ce tap.
    func pinCompleted(_ value: String) {
        guard needsPIN, !isPINVerified, value.count == Self.pinLength, value.allSatisfy(\.isNumber) else { return }
        pin = value
        tapProblem = nil
        isShowingTapSheet = true
        let attempts = scanAttempts
        AutoScan.start(when: { [weak self] in self?.isShowingTapSheet == true && self?.scanAttempts == attempts }) { [weak self] in
            await self?.startScan?()
        }
    }

    /// Feuille fermée : le PIN est effacé, on le retape.
    func cancelTap() {
        guard !isScanning else { return }
        isShowingTapSheet = false
        clearPIN()
    }

    /// « Scan my card » : VERIFY PIN sur la carte lue en A2 (même clé). Renvoie vrai si le PIN est accepté.
    func scan() async -> Bool {
        guard let pin, !isScanning, !isPINVerified else { return false }
        scanAttempts += 1
        isScanning = true
        tapProblem = nil
        defer { isScanning = false }
        do {
            try await signer.verifyPIN(expectedKey: card.publicKey, pin: pin)
            clearPIN()
            isShowingTapSheet = false
            isPINVerified = true
            return true
        } catch ChipError.cancelled {
            // Feuille NFC fermée : on reste sur la feuille du tap, le PIN est gardé.
            return false
        } catch ChipError.wrongPIN(let retriesLeft) {
            wrongPIN(.wrong(triesLeft: retriesLeft))
            return false
        } catch ChipError.pinLocked {
            wrongPIN(.blocked)
            return false
        } catch let error as ChipError {
            tapProblem = OnboardingProblem(kind: AccountSetupModel.problemKind(for: error), technicalDetails: OnboardingModel.details(error))
            return false
        } catch {
            tapProblem = OnboardingProblem(kind: .readFailed, technicalDetails: OnboardingModel.details(error))
            return false
        }
    }

    private func wrongPIN(_ state: ChimpPinState) {
        clearPIN()
        isShowingTapSheet = false
        pinState = state
    }

    private func clearPIN() {
        pin = nil
        pinEntry = ""
    }

    // MARK: Welcome back!

    var trimmedFirstName: String { firstName.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedCardName: String { cardName.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// « Welcome back! » est nécessaire : le prénom, le nom ou la couleur de la carte manquent sur ce téléphone.
    var needsWelcomeBack: Bool { asksFirstName || asksCard }

    var canSave: Bool {
        guard isPINVerified else { return false }
        if asksFirstName, trimmedFirstName.isEmpty || trimmedFirstName.count > AccountSetupModel.maximumFirstNameLength { return false }
        if asksCard, trimmedCardName.isEmpty || trimmedCardName.count > AccountSetupModel.maximumCardNameLength { return false }
        return true
    }

    /// Ouvre le compte sur ce téléphone, avec ce que « Welcome back! » a demandé. Le Wallet remplace alors l'onboarding.
    func save() throws {
        guard canSave else { return }
        saveError = nil
        do {
            try session.signIn(
                account: account,
                card: SavedCard(
                    publicKey: card.publicKey.hex, chip: card.kind.rawValue, tokenID: tokenID, pocket: pocket,
                    name: asksCard ? trimmedCardName : nil, color: asksCard ? cardColor.rawValue : nil,
                    usesDesign: asksCard ? usesCardDesign : nil
                ),
                firstName: asksFirstName ? trimmedFirstName : nil
            )
        } catch {
            saveError = OnboardingModel.details(error)
            throw error
        }
    }
}
