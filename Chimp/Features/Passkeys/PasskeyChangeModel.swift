import CoreNFC
import Foundation
import Observation

/// Une passkey créée pour un Main, pas encore listée par lui. Que des valeurs publiques.
struct PasskeyToAdd: Codable, Equatable, Sendable {
    var account: String
    var credentialID: Data
    /// Point SEC1 de 65 octets.
    var publicKey: Data
    /// Elle déverrouille le compte de frais de ce téléphone : tant qu'elle n'est pas sur le Main, une réinstallation
    /// perdrait ce compte (le Wallet le rappelle).
    var paysFees: Bool?
    /// La signature de `bound` par le compte de frais de ce téléphone (`FeeAccount.sign(note:)`). `nil` dans une note
    /// écrite avant elle, qui ne se reprend pas.
    var binding: Data?

    var bound: [Data] { [Data(account.utf8), credentialID, publicKey] }

    var signer: PasskeySigner {
        PasskeySigner(publicKey: publicKey, credentialID: credentialID, relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash())
    }
}

/// Ce dont l'ajout et le retrait d'une passkey ont besoin sur la chaîne. `ChainPasskeyChangeService` dans l'app,
/// `MockPasskeyChangeService` pour le simulateur.
protocol PasskeyChangeService {
    func passkeys(of account: String) async throws -> [PasskeySigner]
    func prepare(account: String, change: CardMembershipClient.PasskeyChange) async throws -> CardMembershipClient.PreparedPasskeyChange
    func needsRefresh(_ prepared: CardMembershipClient.PreparedPasskeyChange) async throws -> Bool
    func submit(_ prepared: CardMembershipClient.PreparedPasskeyChange, signed: Approval) async throws -> String
    /// Le compte de frais que ce téléphone connaît pour `account`, s'il n'a pas encore reçu d'XLM.
    func unfundedFeeAccount(of account: String) async throws -> String?
    func waitForFunds(_ address: String) async throws
    /// Le Main fait-il tourner un code qui prend des passkeys (`UpdateRun.takesPasskeys`) ?
    func runsPasskeyCode(_ account: String) async throws -> Bool
}

struct ChainPasskeyChangeService: PasskeyChangeService {
    let config: ChimpNetworkConfig
    let payer: FeePayer

    init(config: ChimpNetworkConfig, payer: FeePayer? = nil) {
        self.config = config
        self.payer = payer ?? FeeAccounts.live(config).payer
    }

    private var membership: CardMembershipClient { CardMembershipClient(client: SorobanClient(config: config), config: config) }

    func passkeys(of account: String) async throws -> [PasskeySigner] { try await membership.passkeys(account: account) }

    func prepare(account: String, change: CardMembershipClient.PasskeyChange) async throws -> CardMembershipClient.PreparedPasskeyChange {
        try await membership.preparePasskeyChange(account: account, change: change)
    }

    func needsRefresh(_ prepared: CardMembershipClient.PreparedPasskeyChange) async throws -> Bool {
        try await membership.needsRefresh(prepared)
    }

    func submit(_ prepared: CardMembershipClient.PreparedPasskeyChange, signed: Approval) async throws -> String {
        try await membership.submitPasskeyChange(prepared, signed: signed, fee: try await payer(prepared.account))
    }

    func unfundedFeeAccount(of account: String) async throws -> String? {
        guard let address = FeeAccounts.live(config).knownAddress(for: account) else { return nil }
        return try await SorobanClient(config: config).feeAccountState(address)?.isReady == true ? nil : address
    }

    func waitForFunds(_ address: String) async throws { try await SorobanClient(config: config).waitForFunds(address) }

    func runsPasskeyCode(_ account: String) async throws -> Bool {
        let (fleet, executables) = try await ChainUpdatesService(config: config, main: account).read(addresses: [account])
        // Rien de lisible : la simulation de l'ajout tranchera.
        guard let executable = executables[account] else { return true }
        return UpdateRun.takesPasskeys(executable, published: config.contracts.accountCode, chain: fleet.account)
    }
}

/// Ajouter une passkey au Main, ou en retirer une (CLIENT-INTEGRATION §5.10, terminal `startAddPasskey` /
/// `startRemovePasskey`). Pour ajouter : la passkey est créée d'abord, notée, puis un signataire du compte approuve
/// `add_passkey` ; une reprise rejoue la note au lieu d'en créer une seconde. Qui approuve : une carte ou une passkey
/// du compte, des pairs (§5.11, terminal `chooseSigner`) : une seule sorte au compte, elle est prise ; les deux, le
/// choix est proposé sans que l'une passe avant l'autre.
///
/// Le Main doit déjà tourner sur le code qui connaît les passkeys : c'est `MainSignersModel` qui le vérifie et propose
/// la mise à jour avant d'ouvrir ce parcours.
@MainActor
@Observable
final class PasskeyChangeModel {
    enum Mode: Hashable {
        case add
        /// Le point SEC1 de la passkey à retirer.
        case remove(publicKey: Data)
    }

    enum Screen: Equatable {
        /// Revue ; la feuille des passkeys, le PIN et le tap se posent dessus.
        case review
        case sending
        case done
    }

    enum Step: Int, CaseIterable, Comparable {
        case sending
        case confirming

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    enum Phase: Equatable {
        case running(Step)
        case failed(Step, CreationProblem)
    }

    enum Problem: Equatable {
        case card(OnboardingProblem.Kind, details: String)
        case notAMember(details: String)
        case network(details: String)
        case pendingPayment
        case passkey(String)
        case full
        /// Main tourne sur un code qui ne prend pas encore de passkey : sa mise à jour d'abord, payée par le compte de
        /// frais déjà prêt.
        case needsUpdate
    }

    enum ChangeError: Error, LocalizedError {
        case signatureExpired
        case notConfirmedOnChain

        var errorDescription: String? {
            switch self {
            case .signatureExpired: "The approval has expired. Approve it again."
            case .notConfirmedOnChain: "Sent, but the account doesn't show the change yet."
            }
        }
    }

    static let pinLength = 4

    let mode: Mode
    let account: String

    private(set) var screen = Screen.review
    private(set) var phase = Phase.running(.sending)
    var pin = ""
    var pinState = ChimpPinState.entering
    var isShowingPINSheet = false
    var isShowingTapSheet = false
    /// Le compte a des cartes et des passkeys : laquelle approuve.
    var isChoosingApprover = false
    private(set) var isBusy = false
    private(set) var isGettingReady = false
    private(set) var scanAttempts = 0
    private(set) var problem: Problem?
    /// Le compte de frais attend ses XLM : rien n'est signé avant (une approbation expirerait pendant l'attente). La
    /// vue attend (`waitForFunding`) tant qu'elle est ouverte ; en revenant, `start` reprend la même passkey.
    private(set) var fundingAddress: String?
    /// Retirer la passkey dont vient le compte de frais de ce téléphone : son solde (stroops). Sans elle, aucun autre
    /// téléphone ni une réinstallation ne retrouverait ce compte ; seul celui-ci le garde. `nil` : rien à craindre, ou
    /// une graine gardée avant qu'on note sa passkey.
    private(set) var feeAtRisk: Int64?
    /// Une autre passkey du Main peut le reprendre (`moveFeeAccount`).
    private(set) var canMoveFee = false
    /// Le compte de frais a été lu pour ce retrait : sans cette lecture, rien n'est retiré.
    private var feeChecked = false

    private let session: AppSession
    private let signer: ChipSigner
    private let authenticator: any PasskeyAuthenticator
    private let service: PasskeyChangeService
    /// Créée dans ce parcours mais pas encore notée, sa sortie PRF attendue (feuille refermée) : l'essai suivant la lui
    /// redemande, au lieu de créer une seconde passkey.
    private var created: PasskeyAttestation.Registration?
    private var change: CardMembershipClient.PasskeyChange?
    private var prepared: CardMembershipClient.PreparedPasskeyChange?
    private var signature: Approval?
    private var isRunning = false

    init(mode: Mode, account: String, session: AppSession, signer: ChipSigner, authenticator: any PasskeyAuthenticator, service: PasskeyChangeService) {
        self.mode = mode
        self.account = account
        self.session = session
        self.signer = signer
        self.authenticator = authenticator
        self.service = service
    }

    /// Un PIN à demander avant le tap : au moins une carte du compte en a un (comme un envoi depuis Main).
    var usesPIN: Bool {
        let cards = session.wallet.account?.cards ?? []
        return cards.isEmpty || cards.contains { $0.chip != ChipKind.duox.rawValue }
    }

    // MARK: Le compte de frais de la passkey retirée

    /// Une lecture ratée ne vaut pas « rien à craindre » : `problem` le dit, et `start` relit avant de retirer.
    func checkFeeAtRisk() async {
        guard case .remove(let key) = mode else { return }
        feeAtRisk = nil
        guard let address = FeeAccounts(config: session.config, authenticator: authenticator).knownAddress(for: account) else {
            feeChecked = true
            return
        }
        do {
            let listed = try await service.passkeys(of: account)
            // Jamais financé : rien à perdre.
            if let state = try await SorobanClient(config: session.config).feeAccountState(address) {
                // La passkey dont vient la graine : la retirer, c'est perdre ce compte de frais partout ailleurs qu'ici. Une
                // graine gardée par une version d'avant ne le dit pas : tenue pour à risque.
                let source = FeeKeyStore.item(account)?.credential
                let fromRemoved = listed.first { $0.publicKey == key }?.credentialID == source || !listed.contains { $0.credentialID == source }
                feeAtRisk = fromRemoved ? state.balance : nil
                canMoveFee = listed.contains { $0.publicKey != key }
            }
            feeChecked = true
        } catch {
            problem = .network(details: error.technicalDetails)
        }
    }

    /// « Move it to another passkey » : une autre passkey du Main déverrouille son propre compte de frais, et tout
    /// l'ancien y part (`mergeFeeAccount`) ; c'est lui qui paie ensuite, ce retrait compris. La nouvelle graine n'est
    /// gardée qu'une fois l'ancien compte vidé : un échec laisse tout comme avant, et un nouvel essai reprend là. Si
    /// c'est le même compte (une graine d'avant, qui venait en fait de cette autre passkey), il n'y a rien à déplacer :
    /// seule sa passkey est notée.
    func moveFeeAccount() async {
        guard case .remove(let key) = mode, !isBusy else { return }
        isBusy = true
        problem = nil
        defer { isBusy = false }
        let fees = FeeAccounts(config: session.config, authenticator: authenticator)
        do {
            guard let old = try await fees.known(for: account) else { return }
            let (new, assertion) = try await fees.unlock(account) { $0.publicKey != key }
            // L'ancien déjà fusionné (un essai dont la confirmation s'est perdue) : `mergeFeeAccount` n'a rien à envoyer.
            if new.address != old.address { try await SorobanClient(config: session.config).mergeFeeAccount(old, into: new.address) }
            _ = try fees.remember(prf: assertion.prfOutput, credential: assertion.credentialID, for: account)
            feeAtRisk = nil
        } catch let error as FeeAccountError {
            // Trop peu pour payer la fusion, passkey sans PRF… : sa phrase à elle, pas « Stellar injoignable ».
            problem = .passkey(error.localizedDescription)
        } catch let error as PasskeyError {
            problem = error.fault == .cancelled ? nil : .passkey(Self.message(for: error))
        } catch {
            problem = .network(details: error.technicalDetails)
        }
    }

    // MARK: Revue

    /// « Add a passkey » / « Remove it » : pour ajouter, la passkey d'abord (ou celle déjà notée pour ce compte), puis
    /// l'appel simulé, puis qui approuve : une passkey du compte, ou une carte (PIN s'il en faut un, puis tap).
    func start() async {
        guard !isBusy else { return }
        problem = nil
        if session.wallet.pendingSend != nil {
            problem = .pendingPayment
            return
        }
        guard let prepared = await getReady() else { return }
        switch prepared.approvers.route {
        case .choice: isChoosingApprover = true
        case .passkey: await signWithPasskey()
        case .card: signWithCard()
        }
    }

    private func getReady() async -> CardMembershipClient.PreparedPasskeyChange? {
        isBusy = true
        defer { isBusy = false }
        do {
            change = switch mode {
            case .add: .add(try await passkeyToAdd())
            case .remove(let key): .remove(publicKey: key)
            }
            if case .remove = mode, !feeChecked {
                await checkFeeAtRisk()
                // Un risque que la revue ne montrait pas encore : il est montré, et un second « Remove it » retire.
                guard feeChecked, feeAtRisk == nil else { return nil }
            }
            fundingAddress = try await service.unfundedFeeAccount(of: account)
            if fundingAddress != nil { return nil }
            if case .add = mode, try await !service.runsPasskeyCode(account) {
                problem = .needsUpdate
                return nil
            }
        } catch FeeAccountError.noPRF {
            // Cette passkey ne déverrouillera jamais de compte de frais : oubliée, le prochain essai en crée une autre.
            created = nil
            try? session.savePasskeyToAdd(nil)
            problem = .passkey(FeeAccountError.noPRF.localizedDescription)
            return nil
        } catch let error as PasskeyError {
            problem = error.fault == .cancelled ? nil : .passkey(Self.message(for: error))
            return nil
        } catch PasskeyLimit.full {
            problem = .full
            return nil
        } catch {
            problem = .network(details: error.technicalDetails)
            return nil
        }
        return await prepared()
    }

    /// L'appel simulé, refait s'il a vieilli (le PIN, la feuille, prennent du temps). `nil` : `problem` dit pourquoi.
    private func prepared() async -> CardMembershipClient.PreparedPasskeyChange? {
        guard let change else { return nil }
        do {
            if let current = prepared, try await !service.needsRefresh(current) { return current }
            prepared = try await service.prepare(account: account, change: change)
            return prepared
        } catch {
            problem = .network(details: error.technicalDetails)
            return nil
        }
    }

    func signWithCard() {
        isChoosingApprover = false
        if usesPIN, pin.count != Self.pinLength {
            pin = ""
            isShowingPINSheet = true
        } else {
            autoScan()
        }
    }

    /// La feuille du système, limitée aux passkeys que le compte liste ; la passkey qu'on ajoute n'en est pas encore.
    func signWithPasskey() async {
        guard !isBusy else { return }
        isChoosingApprover = false
        isBusy = true
        problem = nil
        defer { isBusy = false }
        guard let prepared = await prepared() else { return }
        do {
            signature = try await PasskeyMainSigning.sign(digest: prepared.digest, approvers: prepared.approvers, authenticator: authenticator)
        } catch {
            problem = error.fault == .cancelled ? nil : .passkey(error.approvalMessage)
            return
        }
        screen = .sending
        await run()
    }

    private enum PasskeyLimit: Error { case full }

    /// La passkey à ajouter : celle de la note si elle est pour ce compte, pas encore listée et signée (`isSigned`), sinon
    /// une nouvelle, notée **avant** toute approbation. Le plafond est compté avant la feuille du système.
    private func passkeyToAdd() async throws -> PasskeySigner {
        let fees = FeeAccounts(config: session.config, authenticator: authenticator)
        let listed = try await service.passkeys(of: account)
        if let note = session.passkeyToAdd, note.account == account {
            if !listed.contains(where: { $0.publicKey == note.publicKey }), try await isSigned(note, fees) { return note.signer }
            try session.savePasskeyToAdd(nil)
        }
        guard listed.count < PasskeyWebAuthn.maxPasskeys else { throw PasskeyLimit.full }
        let registration = if let created { created } else { try await createPasskey(fees, hasPasskeys: !listed.isEmpty) }
        created = registration
        var note = PasskeyToAdd(account: account, credentialID: registration.credentialID, publicKey: registration.publicKey)
        // Un compte de frais déjà connu reste celui qui paie. Un Main qui n'en a pas sur ce téléphone (rien que des cartes,
        // ou des passkeys d'ailleurs ou sans PRF) le gagne ici : celui de la passkey ajoutée, qui paiera l'ajout.
        if let fee = try await fees.known(for: account) {
            note.binding = try fee.sign(note: note.bound)
            try session.savePasskeyToAdd(note)
        } else {
            let prf = try await fees.prf(of: registration.credentialID, created: registration.prfOutput)
            note.paysFees = true
            note.binding = try fees.derive(prf: prf).sign(note: note.bound)
            // La note d'abord : un compte de frais gardé sans elle serait financé sans que rien ne rappelle d'ajouter sa passkey.
            try session.savePasskeyToAdd(note)
            _ = try fees.remember(prf: prf, credential: registration.credentialID, for: account)
        }
        created = nil
        return note.signer
    }

    /// Revue de sécurité (variante de H4-c) : le fichier du portefeuille, qu'une sauvegarde restaure, ne décide pas quelle
    /// clé devient signataire. Une note que le compte de frais de ce téléphone n'a pas signée est oubliée. Sur un téléphone
    /// restauré, qui n'a pas sa graine, la passkey notée la redonne (Face ID) si c'est d'elle que vient le compte de frais ;
    /// il n'est gardé que s'il a bien signé la note. La feuille refermée la laisse, comme pour une naissance.
    private func isSigned(_ note: PasskeyToAdd, _ fees: FeeAccounts) async throws -> Bool {
        if let fee = try await fees.known(for: account) { return fee.signed(note: note.bound, note.binding) }
        guard note.paysFees == true else { return false }
        let prf = try await fees.prf(of: note.credentialID)
        guard try fees.derive(prf: prf).signed(note: note.bound, note.binding) else { return false }
        _ = try fees.remember(prf: prf, credential: note.credentialID, for: account)
        return true
    }

    private func createPasskey(_ fees: FeeAccounts, hasPasskeys: Bool) async throws -> PasskeyAttestation.Registration {
        // Une passkey listée, présente ici, déverrouille peut-être un compte de frais déjà financé : elle d'abord. Sans
        // elle (ailleurs, sans PRF, ou refusée), la passkey ajoutée en déverrouille un.
        if hasPasskeys, fees.knownAddress(for: account) == nil, !FeeAccounts.unlockFailed.contains(account) {
            _ = try? await fees.payer(for: account)
        }
        // Un sel neuf par passkey : le même identifiant remplacerait la passkey précédente sur cet authentificateur.
        let handle = try PasskeyWebAuthn.userHandle(salt: SorobanAuth.randomBytes(count: 32), account: account)
        let registration = try await authenticator.createPasskey(userHandle: handle, displayName: PasskeyAccountBirth.displayName)
        guard registration.relyingPartyIDHash == PasskeyWebAuthn.relyingPartyIDHash() else {
            throw PasskeyError.invalid("the new passkey belongs to a different site")
        }
        return registration
    }

    /// Attend les XLM du compte de frais, puis reprend l'ajout. Annulée quand la vue se ferme.
    func waitForFunding() async {
        guard let address = fundingAddress else { return }
        do { try await service.waitForFunds(address) } catch { return }
        // Hors de la tâche de la vue : vider `fundingAddress` change son identifiant, et SwiftUI l'annulerait en plein envoi.
        fundingAddress = nil
        await Task { await start() }.value
    }

    func pinEntered(_ value: String) {
        guard value.count == Self.pinLength else { return }
        pin = value
        isShowingPINSheet = false
        autoScan()
    }

    private func autoScan() {
        isShowingTapSheet = true
        let attempts = scanAttempts
        AutoScan.start(when: { [weak self] in self?.isShowingTapSheet == true && self?.scanAttempts == attempts }) { [weak self] in
            await self?.scan()
        }
    }

    func cancelSigning() {
        guard !isBusy else { return }
        pin = ""
        pinState = .entering
        isShowingPINSheet = false
        isShowingTapSheet = false
        isChoosingApprover = false
    }

    // MARK: Tap

    func scan() async {
        guard !isBusy else { return }
        scanAttempts += 1
        isBusy = true
        problem = nil
        isGettingReady = true
        defer {
            isBusy = false
            isGettingReady = false
        }
        guard let prepared = await prepared() else { return }
        isGettingReady = false
        do {
            signature = .card(try await signer.sign(digests: [prepared.digest], acceptedKeys: prepared.approvers.cards, pin: pin.isEmpty ? nil : pin))
            pin = ""
            pinState = .entering
            isShowingTapSheet = false
            screen = .sending
            await run()
        } catch ChipError.cancelled {
            return
        } catch ChipError.wrongPIN(let retriesLeft) {
            pinFailed(.wrong(triesLeft: retriesLeft))
        } catch ChipError.pinLocked {
            pinFailed(.blocked)
        } catch ChipError.pinRequired {
            pinFailed(.entering)
        } catch ChipError.cardNotAccepted(let tapped) {
            problem = .notAMember(details: tapped.hex)
        } catch let error as ChipError {
            problem = .card(AccountSetupModel.problemKind(for: error), details: error.technicalDetails)
        } catch {
            problem = .card(.readFailed, details: error.technicalDetails)
        }
    }

    private func pinFailed(_ state: ChimpPinState) {
        pin = ""
        pinState = state
        isShowingTapSheet = false
        isShowingPINSheet = true
    }

    // MARK: Envoi et confirmation

    /// L'appel s'il reste à faire (la chaîne le dit), puis relecture de `passkeys()`. Relancé par « Try again » : rien
    /// n'est envoyé deux fois.
    func run() async {
        guard !isRunning, let change else { return }
        isRunning = true
        defer { isRunning = false }
        var step = Step.sending
        do {
            phase = .running(.sending)
            if try await !isDone(change) {
                guard let prepared, let signature else { throw ChangeError.signatureExpired }
                if try await service.needsRefresh(prepared) { throw ChangeError.signatureExpired }
                _ = try await service.submit(prepared, signed: signature)
            }
            step = .confirming
            phase = .running(.confirming)
            guard try await isDone(change) else { throw ChangeError.notConfirmedOnChain }
            if case .add = change { try session.savePasskeyToAdd(nil) }
            screen = .done
        } catch {
            phase = .failed(step, Self.problem(for: error))
        }
    }

    private func isDone(_ change: CardMembershipClient.PasskeyChange) async throws -> Bool {
        let listed = try await service.passkeys(of: account).map(\.publicKey)
        return switch change {
        case .add(let signer): listed.contains(signer.publicKey)
        case .remove(let key): !listed.contains(key)
        }
    }

    static func problem(for error: Error) -> CreationProblem {
        let details = error.technicalDetails
        return switch error {
        case ChangeError.signatureExpired: CreationProblem(kind: .signatureExpired, technicalDetails: details)
        case ChangeError.notConfirmedOnChain: CreationProblem(kind: .notConfirmed, technicalDetails: details)
        default: CreationProblem.from(error)
        }
    }

    static func message(for error: PasskeyError, signing: Bool = false) -> String {
        switch error.fault {
        case .unsupported: String(localized: "This iPhone can't use a passkey. Check that it has a passcode.")
        case .timeout: String(localized: "The passkey sheet closed on its own. Try again.")
        // Le compte de frais d'un envoi, la première fois sur ce téléphone : aucune passkey du Main ici, ou Face ID fermé.
        case .notHere: FeeAccountError.notSetUp.localizedDescription
        case .cancelled, .invalid: signing
            ? String(localized: "That passkey didn't approve it. Nothing was sent. Try again.")
            : String(localized: "That passkey didn't work. Nothing was added. Try again.")
        }
    }

    func newTapAfterFailure() {
        guard case .failed(_, let problem) = phase, problem.needsNewTap else { return }
        prepared = nil
        signature = nil
        screen = .review
    }

    func retry() {
        guard case .failed(_, let problem) = phase, !problem.needsNewTap else { return }
        Task { await run() }
    }

    var blocksLeaving: Bool { isBusy || isRunning || (screen == .sending && !isFailed) }

    var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }
}

extension PasskeyChangeModel {
    /// La chaîne de la session. Sans NFC (simulateur), les builds Debug et Admin prennent une fausse chaîne, la même
    /// pour la liste et le parcours, pour qu'une passkey ajoutée apparaisse dans la liste.
    static func liveService(_ session: AppSession) -> PasskeyChangeService {
        #if DESIGN_CATALOG
        if !NFCTagReaderSession.readingAvailable { return MockPasskeyChangeService.shared }
        #endif
        return ChainPasskeyChangeService(config: session.config)
    }

    /// La vraie carte, la vraie feuille des passkeys et le réseau de la session. Sans NFC (simulateur), les builds Debug
    /// et Admin prennent une carte et une passkey factices, sur une copie en mémoire de la session.
    static func live(mode: Mode, account: String, session: AppSession) -> PasskeyChangeModel {
        #if DESIGN_CATALOG
        if !NFCTagReaderSession.readingAvailable {
            let scratch = AppSession(store: InMemoryLocalWalletStore(session.wallet), config: session.config)
            let key = Data([0x04]) + Data((0..<64).map { _ in UInt8.random(in: 0...255) })
            let registration = PasskeyAttestation.Registration(
                publicKey: key, credentialID: Data(key.suffix(16)), relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash()
            )
            return PasskeyChangeModel(
                mode: mode, account: account, session: scratch, signer: MockChipSigner(),
                authenticator: MockPasskeyAuthenticator(registration: .success(registration)), service: liveService(session)
            )
        }
        #endif
        return PasskeyChangeModel(
            mode: mode, account: account, session: session, signer: NFCChipSigner(),
            authenticator: SystemPasskeyAuthenticator(), service: liveService(session)
        )
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Fausse chaîne : le compte gagne ou perd la passkey comme sur la chaîne, rien ne part. Pour le simulateur.
final class MockPasskeyChangeService: PasskeyChangeService {
    static let shared = MockPasskeyChangeService()

    private var listed: [PasskeySigner]
    private let cards: [ChipPublicKey]
    private let ledger: UInt32 = 1000

    init(passkeys: [PasskeySigner] = [], cards: [ChipPublicKey] = []) {
        listed = passkeys
        self.cards = cards
    }

    func passkeys(of account: String) async throws -> [PasskeySigner] { listed }

    func prepare(account: String, change: CardMembershipClient.PasskeyChange) async throws -> CardMembershipClient.PreparedPasskeyChange {
        try await Task.sleep(for: .milliseconds(600))
        let declared = try DeclaredAuthorization(
            authorizer: account,
            invocation: try SorobanAuth.contractInvocation(contract: account, function: change.function, arguments: try change.arguments()),
            passphrase: ChimpNetworkConfig.testnet.passphrase, expirationLedger: ledger + SorobanAuth.expirationLedgers, nonce: 7
        )
        return CardMembershipClient.PreparedPasskeyChange(
            account: account, change: change,
            authorization: declared,
            approvers: Approvers(cards: cards.isEmpty ? [try ChipPublicKey(Data([0x04]) + Data(repeating: 0x07, count: 64))] : cards, passkeys: listed)
        )
    }

    func needsRefresh(_ prepared: CardMembershipClient.PreparedPasskeyChange) async throws -> Bool { false }

    func unfundedFeeAccount(of account: String) async throws -> String? { nil }

    func waitForFunds(_ address: String) async throws {}

    func runsPasskeyCode(_ account: String) async throws -> Bool { true }

    func submit(_ prepared: CardMembershipClient.PreparedPasskeyChange, signed: Approval) async throws -> String {
        try await Task.sleep(for: .milliseconds(600))
        switch prepared.change {
        case .add(let signer): listed.append(signer)
        case .remove(let key): listed.removeAll { $0.publicKey == key }
        }
        return String(repeating: "e", count: 64)
    }
}
#endif
