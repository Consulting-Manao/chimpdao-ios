import Observation
import stellarsdk
import SwiftUI

/// Créer un compte, ou le rouvrir, **sans carte** : le parcours derrière « I don't have a card yet ».
///
/// Il reste volontairement court. Un compte à passkey n'a ni PIN, ni nom de carte, ni code de
/// déblocage, ni double tap : il n'y a qu'un prénom à demander, puis la chaîne fait le reste. Les
/// écrans de la carte ne sont donc pas détournés — seul ``YourNameView`` est repris tel quel, parce
/// qu'il est générique sur ``FirstNameEditing``.
///
/// Cartes et passkeys sont des **pairs** (§5.11) : rien ici ne présente la passkey comme un repli ni
/// comme une solution au rabais, et rien ne pousse vers l'une ou l'autre.
@MainActor
@Observable
final class PasskeyOnboardingModel: FirstNameEditing {
    enum Phase: Equatable {
        case idle
        case working
        /// Compte ouvert : l'onboarding est fini.
        case done(account: String)
        case failed(String)
    }

    var firstName = ""
    /// « + Add an account » (I6) : la passkey choisie peut très bien être celle du compte **déjà
    /// affiché**. Il n'y a alors rien à ouvrir, et réenregistrer le même compte ferait disparaître
    /// l'écran sans un mot. Hors de ce parcours, rouvrir le compte courant est inoffensif.
    var refusesCurrentAccount = false
    private(set) var phase: Phase = .idle
    /// Étape atteinte, pour l'afficher. La dernière atteinte est gardée même après un échec, pour
    /// montrer *où* ça a cassé plutôt qu'une liste vierge.
    private(set) var step: PasskeyBirthStep?
    /// Le compte de frais à financer, pendant l'attente de ses XLM.
    private(set) var fundingAddress: String?
    /// Une passkey qui n'ouvre aucun compte mais dont le compte de frais tient des XLM (`PasskeySignInOutcome`) : on
    /// les rend, vers un portefeuille de la personne.
    private(set) var stranded: (account: String, fee: FeeAccount, state: FeeAccountState)?
    var recoveryDestination = ""
    /// La personne confirme que la destination est à elle, pas une plateforme d'échange : beaucoup ne créditent pas
    /// une fusion de compte, et l'argent s'y perdrait.
    var isOwnWallet = false
    /// L'adresse où les XLM sont partis, pour le dire.
    private(set) var recoveredTo: String?

    private let session: AppSession
    private let authenticator: any PasskeyAuthenticator

    init(session: AppSession, authenticator: any PasskeyAuthenticator = SystemPasskeyAuthenticator()) {
        self.session = session
        self.authenticator = authenticator
    }

    var trimmedFirstName: String { firstName.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canContinueFromName: Bool { !trimmedFirstName.isEmpty }
    var isWorking: Bool { phase == .working }

    var failure: String? {
        if case .failed(let reason) = phase { return reason }
        return nil
    }

    var createdAccount: String? {
        if case .done(let account) = phase { return account }
        return nil
    }

    // MARK: Créer

    /// Crée la passkey puis le compte, et ouvre ce compte sur le téléphone. Reprenable : si une
    /// création a été interrompue, elle repart de sa note au lieu d'en commencer une seconde (§5.8).
    func create() async {
        creation?.cancel()
        let task = Task { await runCreation() }
        creation = task
        await task.value
    }

    /// « Not now » pendant l'attente des XLM : rien n'est encore envoyé.
    func stopCreating() {
        creation?.cancel()
    }

    private var creation: Task<Void, Never>?

    private func runCreation() async {
        phase = .working
        step = nil
        fundingAddress = nil
        var birth = PasskeyAccountBirth.live(session: session, authenticator: authenticator)
        birth.onStep = { [weak self] in self?.step = $0 }
        birth.onFunding = { [weak self] in self?.fundingAddress = $0 }
        do {
            let born = try await birth.run()
            try session.signIn(account: born.account, passkeys: [born.signer], firstName: trimmedFirstName)
            phase = .done(account: born.account)
        } catch where Task.isCancelled {
            // « Back » pendant l'attente des XLM : la note garde la passkey et son sel, « Create » reprend là.
            phase = .idle
        } catch {
            phase = .failed(Self.wording(error))
        }
    }

    // MARK: Rouvrir

    /// Connexion par la seule passkey : la personne la choisit, la chaîne dit à quel compte elle
    /// appartient (§5.9). Aucun prénom n'est demandé — s'il est connu de ce téléphone il revient, sinon
    /// il se règle plus tard.
    func signIn() async {
        phase = .working
        let config = session.config
        let client = SorobanClient(config: config)
        let signIn = PasskeySignIn(
            accounts: ChimpAccountClient(client: client, config: config),
            client: client,
            config: config,
            authenticator: authenticator
        )
        do {
            let result: PasskeySignInResult
            switch try await signIn.run() {
            case .signedIn(let signedIn):
                result = signedIn
            case .strandedFees(let account, let credential, let fee, let state):
                // Sa note est encore là (création ou ajout en cours sur ce téléphone) : il se finit, rien n'est rendu. Pas
                // la graine du trousseau, qui survit à une réinstallation, quand la note, elle, est perdue.
                guard session.passkeyBirthNote?.credentialID != credential, session.passkeyToAdd?.credentialID != credential else {
                    phase = .failed(String(localized: "This passkey's setup isn't finished yet. Finish it on this iPhone."))
                    return
                }
                stranded = (account, fee, state)
                recoveryDestination = ""
                isOwnWallet = false
                phase = .idle
                return
            }
            if refusesCurrentAccount, session.wallet.account?.address == result.account {
                phase = .failed(Self.alreadyOpenWording)
                return
            }
            try session.signIn(account: result.account, passkeys: result.passkeys)
            phase = .done(account: result.account)
        } catch {
            phase = .failed(Self.signInWording(error))
        }
    }

    /// Tout le compte de frais part vers un portefeuille de la personne, et le compte de frais disparaît.
    func recover() async {
        guard let stranded, isOwnWallet else { return }
        let destination = recoveryDestination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? KeyPair(accountId: destination)) != nil, destination != stranded.fee.address else {
            phase = .failed(String(localized: "That isn't a Stellar address. It starts with G and has 56 characters."))
            return
        }
        phase = .working
        do {
            _ = try await SorobanClient(config: session.config).mergeFeeAccount(stranded.fee, into: destination)
            // Une graine restée au trousseau (réinstallation) ne déverrouille plus qu'un compte disparu.
            if FeeAccounts(config: session.config, authenticator: authenticator).known(for: stranded.account)?.address == stranded.fee.address {
                FeeKeyStore.forget(stranded.account)
            }
            self.stranded = nil
            isOwnWallet = false
            recoveredTo = destination
            phase = .idle
        } catch {
            phase = .failed(Self.wording(error))
        }
    }

    /// Le panneau des XLM à rendre fermé : une nouvelle connexion avec la passkey le rouvre.
    func dismissRecovery() {
        stranded = nil
        recoveredTo = nil
        recoveryDestination = ""
        isOwnWallet = false
    }

    func dismissFailure() {
        if case .failed = phase { phase = .idle }
    }

    /// Une faute de passkey annulée n'est pas une erreur à afficher : la personne vient de refermer la
    /// feuille elle-même.
    static func wording(_ error: any Error) -> String {
        if let error = error as? PasskeyError {
            switch error.fault {
            case .cancelled, .notHere: return String(localized: "Nothing was created. You can try again whenever you like.")
            case .timeout: return String(localized: "The Face ID prompt timed out. Try again.")
            case .unsupported: return String(localized: "This iPhone cannot create a passkey. Check that it has a passcode.")
            case .invalid: return error.reason
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    /// Les mêmes fautes, dites pour une **connexion** : rien n'était en train d'être créé, donc
    /// « rien n'a été créé » serait à côté. Les refus de la chaîne gardent leur phrase.
    static func signInWording(_ error: any Error) -> String {
        guard let error = error as? PasskeyError else { return wording(error) }
        switch error.fault {
        case .cancelled, .notHere: return String(localized: "No passkey was chosen. You can try again whenever you like.")
        case .unsupported: return String(localized: "This iPhone cannot use passkeys. Check that it has a passcode.")
        case .timeout, .invalid: return wording(error)
        }
    }

    /// Le refus du compte déjà affiché. À part, pour qu'un test puisse le relire.
    static var alreadyOpenWording: String {
        String(localized: "That passkey opens the account you're already in. Pick another one, or tap a card.")
    }
}

extension PasskeyOnboardingModel {
    /// L'état de chaque étape pour ``ChimpProgressSteps`` : faite, en cours, ratée, à venir.
    func state(of step: PasskeyBirthStep) -> ChimpProgressStep.State {
        guard let reached = self.step else { return .todo }
        if step.rawValue < reached.rawValue { return .done }
        if step.rawValue > reached.rawValue { return .todo }
        if failure != nil { return .failed }
        return createdAccount == nil ? .current : .done
    }

    static func label(_ step: PasskeyBirthStep) -> LocalizedStringKey {
        switch step {
        case .passkey: "Setting up Face ID"
        case .funding: "Activating your fee account"
        case .deploying: "Opening your account"
        case .confirming: "Checking it's really yours"
        }
    }
}

/// L'écran derrière « I don't have a card yet » : créer un compte, ou rouvrir le sien. Les deux sont
/// présentés à égalité, sans qu'aucun soit l'option « normale ».
struct PasskeyStartView: View {
    @Bindable var model: PasskeyOnboardingModel
    let onBack: () -> Void
    let onCreate: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "No card? No problem.", onBack: onBack)
            ScrollView {
                VStack(alignment: .leading, spacing: ChimpSpacing.l) {
                    ChimpySays(text: "You can open an account with Face ID. A card can join it any time.", pose: .head)

                    VStack(alignment: .leading, spacing: ChimpSpacing.m) {
                        point("faceid", "Face ID opens it", "Your iPhone keeps the key. Nothing to write down, nothing to lose.")
                        point("creditcard.fill", "A card can join later", "Add one whenever you like. Both sign for the same account.")
                        point("icloud.fill", "It follows your iPhone", "Reinstall the app and sign back in with Face ID.")
                    }

                    if let failure = model.failure {
                        ChimpFieldMessage(text: untranslated(failure), kind: .error)
                    }
                    if model.stranded != nil {
                        StrandedFeeAccountView(model: model)
                    } else if let address = model.recoveredTo {
                        ChimpFieldMessage(text: "Your XLM were sent to \(DrawerDetailView.shortAddress(address)).", kind: .success)
                    }

                    Image(.chimpyStand)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(maxHeight: 190)
                        .chimpBob(duration: 4.5)
                        .accessibilityHidden(true)
                        .padding(.top, ChimpSpacing.s)
                }
                .padding(.top, ChimpSpacing.xl)
                .padding(.horizontal, ChimpSpacing.screenMargin)
                .padding(.bottom, ChimpSpacing.l)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)

            VStack(spacing: ChimpSpacing.xs) {
                ChimpButton("Create an account with Face ID", size: .large, action: onCreate)
                    .disabled(model.isWorking)
                ChimpButton("I already have one", kind: .link) {
                    Task { await model.signIn() }
                }
                .disabled(model.isWorking)
            }
            .padding(.horizontal, ChimpSpacing.screenMargin)
            .padding(.bottom, ChimpSpacing.l)
        }
        .background(Color(.chimpBackground))
    }

    /// Une raison, avec son icône. Même grammaire que les listes du reste de l'app.
    private func point(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: ChimpSpacing.m) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundStyle(.chimpAccent)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).chimpFont(.rowTitle).foregroundStyle(.chimpTextPrimary)
                Text(detail).chimpFont(.bodyM).foregroundStyle(.chimpTextSecondary)
            }
        }
    }
}

/// Une passkey qui n'ouvre aucun compte, dont le compte de frais tient des XLM : où les renvoyer. Un portefeuille de la
/// personne, jamais une plateforme d'échange ; tout part, le compte de frais compris. S'il ne tient que sa réserve, ce
/// qui le débloque.
struct StrandedFeeAccountView: View {
    @Bindable var model: PasskeyOnboardingModel

    var body: some View {
        VStack(alignment: .leading, spacing: ChimpSpacing.m) {
            Text("Get your XLM back")
                .chimpFont(.sheetTitle)
                .foregroundStyle(.chimpTextPrimary)
                .accessibilityAddTraits(.isHeader)
            Text("This passkey doesn't open an account: its setup never finished, or it was removed. Its fee account still holds \(FeeAccount.xlm(model.stranded?.state.balance ?? 0)) XLM.")
                .chimpFont(.bodyM)
                .foregroundStyle(.chimpTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let stranded = model.stranded, stranded.state.spendable < Int64(FeeAccount.classicOperationFee) {
                Text("That is only the 1 XLM the network locks, which can't pay to move itself. Send 0.01 XLM to this address, then sign in with this passkey again.")
                    .chimpFont(.bodyM)
                    .foregroundStyle(.chimpTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                FeeAccountAddressView(address: stranded.fee.address)
            } else {
                form
            }
        }
    }

    @ViewBuilder
    private var form: some View {
        Text("Send them to a Stellar wallet of yours.")
            .chimpFont(.bodyM)
            .foregroundStyle(.chimpTextSecondary)
        ChimpNoticeBanner(
            text: "Not to an exchange: exchanges often don't credit this kind of transfer, and the XLM would be lost. Use a wallet whose recovery phrase or passkey you hold.",
            marker: .error
        )
        ChimpInputField {
            TextField("Your wallet's address (G…)", text: $model.recoveryDestination)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .chimpFont(.address)
        }
        Toggle(isOn: $model.isOwnWallet) {
            Text("This is my own wallet, not an exchange")
                .chimpFont(.rowTitle)
                .foregroundStyle(.chimpTextPrimary)
        }
        .toggleStyle(ChimpToggleStyle())
        ChimpButton("Send all my XLM there", isLoading: model.isWorking) { Task { await model.recover() } }
            .disabled(model.isWorking || model.recoveryDestination.isEmpty || !model.isOwnWallet)
    }
}

/// « On ouvre ton compte » : les mêmes étapes visibles que pour une carte, pour qu'on sache où on en
/// est au lieu de regarder une roue muette.
struct PasskeyCreatingView: View {
    @Bindable var model: PasskeyOnboardingModel
    let onDone: (String) -> Void
    let onStartOver: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: title, subtitle: subtitle)
            ScrollView {
                VStack(alignment: .leading, spacing: ChimpSpacing.l) {
                    ChimpProgressSteps(steps: PasskeyBirthStep.allCases.map { step in
                        ChimpProgressStep(
                            id: step.rawValue,
                            label: Text(PasskeyOnboardingModel.label(step)),
                            state: model.state(of: step)
                        )
                    })
                    if let failure = model.failure {
                        ChimpySays(text: untranslated(failure), pose: .head)
                    } else if model.step == .funding, let address = model.fundingAddress {
                        FeeAccountFundingView(address: address)
                    } else {
                        ChimpySays(text: "Hang on, I'm setting everything up. It takes a few seconds.", pose: .banana)
                    }
                }
                .padding(.top, ChimpSpacing.xl)
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.bottom, ChimpSpacing.l)
            }
            .scrollBounceBehavior(.basedOnSize)

            actions
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.vertical, ChimpSpacing.l)
        }
        .background(Color(.chimpBackground))
        .blocksSwipeBack(true)
        .task {
            if case .idle = model.phase { await model.create() }
        }
        .onChange(of: model.createdAccount) { _, account in
            if let account { onDone(account) }
        }
    }

    private var title: LocalizedStringKey {
        model.failure == nil ? "Setting up your account" : "Not quite there"
    }

    private var subtitle: LocalizedStringKey {
        model.failure == nil ? "Keep the app open" : "Nothing is lost"
    }

    /// Seule attente que l'on peut quitter : rien n'est encore envoyé, et revenir reprend la même passkey.
    private var isWaitingForXLM: Bool { model.failure == nil && model.step == .funding }

    @ViewBuilder
    private var actions: some View {
        if isWaitingForXLM {
            ChimpButton("Not now", kind: .secondary) {
                model.stopCreating()
                onStartOver()
            }
        } else if model.failure != nil {
            VStack(spacing: ChimpSpacing.xs) {
                ChimpButton("Try again") { Task { await model.create() } }
                ChimpButton("Start over", kind: .link, action: onStartOver)
            }
        } else {
            ChimpButton("Continue", isLoading: true) {}
                .disabled(true)
        }
    }
}
