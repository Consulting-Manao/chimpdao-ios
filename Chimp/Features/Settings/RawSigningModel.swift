import CoreNFC
import Foundation
import Observation

/// Réglages › Sign a transaction (le cœur : `RawSigning`). Coller ou scanner la transaction, la revue de ce que la carte
/// signe, le tap (puis le PIN et un second tap si la carte en a un, la carte relue d'abord : une autre carte ne perd jamais
/// d'essai), et la transaction rendue. Rien n'est envoyé d'ici ; aucune passkey (le cœur ne signe qu'avec une carte).
///
/// L'expiration est fixée par `prepare` : la préparation est refaite juste avant chaque tap qui peut signer, pour que la
/// revue puisse rester ouverte. Seule l'expiration peut changer : une préparation qui signerait autre chose que la revue
/// est refusée.
@Observable
final class RawSigningModel {
    enum Stage: Equatable {
        case input
        case reading
        case review
        case signing(SigningStep)
        case signed(String)
    }

    /// Un tap raté, avant toute signature.
    enum TapIssue: Equatable {
        case card(OnboardingProblem.Kind)
        /// La carte posée n'est pas une carte de ce compte : elle n'a reçu ni PIN ni signature.
        case notOnThisAccount
        /// La préparation refaite avant le tap a échoué.
        case other(String)
    }

    static let pinLength = 4

    var text = ""
    private(set) var stage = Stage.input
    /// Pourquoi rien ne peut être signé (texte de `RawSigning.Refusal` tel quel, ou le réseau).
    private(set) var refusal: String?
    private(set) var plan: RawSigning.Plan?
    var pin = ""
    var pinState = ChimpPinState.entering
    /// La carte lue au premier tap : elle a un PIN, c'est elle seule qui signe ensuite.
    private(set) var card: ChipKeyInfo?
    private(set) var isScanning = false
    private(set) var tapIssue: TapIssue?
    private(set) var technicalDetails: String?

    private var request: RawSigning.Request?
    private let service: RawSigningService
    private let signer: ChipSigner
    private let knownCards: [SavedCard]
    private let knownAccounts: Set<String>

    init(service: RawSigningService, signer: ChipSigner, knownAccounts: [SavedAccount]) {
        self.service = service
        self.signer = signer
        knownCards = knownAccounts.flatMap(\.cards)
        self.knownAccounts = Set(knownAccounts.map(\.address))
    }

    static func live(session: AppSession) -> RawSigningModel {
        let service = RawSigningService(client: SorobanClient(config: session.config), config: session.config)
        #if DESIGN_CATALOG
        if !NFCTagReaderSession.readingAvailable {
            return RawSigningModel(service: service, signer: MockChipSigner(), knownAccounts: session.wallet.openAccounts)
        }
        #endif
        return RawSigningModel(service: service, signer: NFCChipSigner(), knownAccounts: session.wallet.openAccounts)
    }

    var isAccountKnown: Bool { plan.map { knownAccounts.contains($0.account) } ?? false }

    /// Le réseau pour lequel la carte signe : celui de la session, que du XDR collé ne nomme pas (revue de sécurité
    /// F-b0acc3982f).
    var network: StellarNetwork { service.config.network }
    var namesItsNetwork: Bool { request?.networkID != nil }

    /// Le nom donné sur ce téléphone à la carte lue, s'il y en a un.
    var cardName: String? {
        card.flatMap { card in knownCards.first { $0.publicKey == card.publicKey.hex }?.name }
    }

    var isSheetPresented: Bool {
        if case .signing = stage { true } else { false }
    }

    // MARK: Lecture

    func scanned(_ code: String) async {
        text = code
        await read()
    }

    func read() async {
        guard stage == .input, !text.isEmpty else { return }
        stage = .reading
        refusal = nil
        technicalDetails = nil
        do {
            let request = try RawSigning.request(from: text)
            plan = try await service.prepare(request)
            self.request = request
            stage = .review
        } catch {
            refusal = Self.refusal(for: error)
            technicalDetails = error is RawSigning.Refusal ? nil : error.technicalDetails
            stage = .input
        }
    }

    static func refusal(for error: Error) -> String {
        (error as? RawSigning.Refusal)?.errorDescription
            ?? String(localized: "Couldn't reach Stellar. Nothing was signed. Check your connection and try again.")
    }

    /// Retour à la saisie, rien de gardé.
    func startOver() {
        guard !isScanning else { return }
        text = ""
        plan = nil
        request = nil
        refusal = nil
        technicalDetails = nil
        resetSigning()
        stage = .input
    }

    // MARK: Signature

    func approve() {
        guard stage == .review else { return }
        resetSigning()
        autoScan(.tapToRead)
    }

    func pinEntered(_ value: String) {
        guard stage == .signing(.pin), value.count == Self.pinLength else { return }
        pin = value
        autoScan(.tapToSign)
    }

    func cancelSigning() {
        guard isSheetPresented, !isScanning else { return }
        resetSigning()
        stage = .review
    }

    private func resetSigning() {
        pin = ""
        pinState = .entering
        card = nil
        tapIssue = nil
        technicalDetails = nil
    }

    private func autoScan(_ step: SigningStep) {
        stage = .signing(step)
        AutoScan.start(when: { [weak self] in self?.stage == .signing(step) && self?.isScanning == false }) { [weak self] in
            await self?.scanCard()
        }
    }

    func scanCard() async {
        guard case .signing(let step) = stage, step != .pin, !isScanning, let request else { return }
        isScanning = true
        tapIssue = nil
        defer { isScanning = false }
        do {
            let fresh = try await service.prepare(request)
            // Revue de sécurité F-18ec65587f : refaite au tap, la préparation repasse par le RPC ; la carte ne signe que ce
            // que la revue a montré.
            guard let reviewed = plan, fresh.matches(reviewed) else { throw RawSigning.Refusal.changedSinceReview }
            plan = fresh
            switch step {
            case .tapToRead:
                switch try await signer.readOrSign(digests: [fresh.digest], acceptedKeys: fresh.acceptedKeys) {
                case .signed(let signed): try finish(fresh, signed)
                case .needsPIN(let read):
                    card = read
                    stage = .signing(.pin)
                }
            case .tapToSign, .pin:
                guard let card else { return }
                try finish(fresh, try await signer.sign(digests: [fresh.digest], acceptedKeys: [card.publicKey], pin: pin))
            }
        } catch {
            handleTapError(error, step: step)
        }
    }

    private func finish(_ plan: RawSigning.Plan, _ signed: CardSignatures) throws {
        guard let signature = signed.signatures.first else { throw ChipError.malformedResponse("no signature") }
        let envelope = try plan.signedEnvelope(card: signed.card, signature: signature)
        pin = ""
        stage = .signed(envelope)
    }

    private func handleTapError(_ error: Error, step: SigningStep) {
        technicalDetails = error.technicalDetails
        switch error {
        case ChipError.cancelled:
            technicalDetails = nil
        case ChipError.wrongPIN(let triesLeft):
            pin = ""
            pinState = .wrong(triesLeft: triesLeft)
            stage = .signing(.pin)
        case ChipError.pinLocked:
            pin = ""
            pinState = .blocked
            stage = .signing(.pin)
        case ChipError.cardNotAccepted:
            tapIssue = .notOnThisAccount
        case let chip as ChipError:
            tapIssue = .card(AccountSetupModel.problemKind(for: chip))
        case let refusal as RawSigning.Refusal:
            // Le compte a changé depuis la revue (sa dernière carte retirée…) : retour à la saisie, la raison dite.
            resetSigning()
            plan = nil
            self.refusal = refusal.errorDescription
            stage = .input
        default:
            tapIssue = .other(Self.refusal(for: error))
        }
    }
}
