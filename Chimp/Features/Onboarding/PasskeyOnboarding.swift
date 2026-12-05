import Observation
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
    private(set) var phase: Phase = .idle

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
        phase = .working
        let config = session.config
        let client = SorobanClient(config: config)
        let birth = PasskeyAccountBirth(
            accounts: ChimpAccountClient(client: client, config: config),
            client: client,
            config: config,
            authenticator: authenticator,
            feeSigner: WorkerFeeSigner(url: config.feeSignerURL),
            fleetReader: ChainFleetReader(
                reader: SimulationReader(client: client, source: config.feePayer),
                factory: config.contracts.factory
            ),
            readNote: { [session] in session.passkeyBirthNote },
            writeNote: { [session] in try session.savePasskeyBirthNote($0) }
        )
        do {
            let born = try await birth.run()
            try session.signIn(account: born.account, passkeys: [born.signer], firstName: trimmedFirstName)
            phase = .done(account: born.account)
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
            let result = try await signIn.run()
            try session.signIn(account: result.account, passkeys: result.passkeys)
            phase = .done(account: result.account)
        } catch {
            phase = .failed(Self.wording(error))
        }
    }

    func dismissFailure() {
        if case .failed = phase { phase = .idle }
    }

    /// Une faute de passkey annulée n'est pas une erreur à afficher : la personne vient de refermer la
    /// feuille elle-même.
    static func wording(_ error: any Error) -> String {
        if let error = error as? PasskeyError {
            switch error.fault {
            case .cancelled: return String(localized: "Nothing was created. You can try again whenever you like.")
            case .timeout: return String(localized: "The Face ID prompt timed out. Try again.")
            case .unsupported: return String(localized: "This iPhone cannot create a passkey. Check that it has a passcode.")
            case .invalid: return error.reason
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? "\(error)"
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
                VStack(alignment: .leading, spacing: ChimpSpacing.m) {
                    ChimpySays(text: "You can open an account with Face ID. A card can join it any time.", pose: .head)
                    Text("Your account is yours either way: a card and Face ID are two ways to sign, not a main one and a spare.")
                        .chimpFont(.bodyM)
                        .foregroundStyle(.chimpTextSecondary)
                        .padding(.top, ChimpSpacing.s)
                    if let failure = model.failure {
                        ChimpFieldMessage(text: untranslated(failure), kind: .error)
                    }
                }
                .padding(.horizontal, ChimpSpacing.screenMargin)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(spacing: ChimpSpacing.m) {
                ChimpButton("Create an account with Face ID", size: .large, action: onCreate)
                    .disabled(model.isWorking)
                ChimpButton("I already have one", kind: .secondary) {
                    Task { await model.signIn() }
                }
                .disabled(model.isWorking)
            }
            .padding(.horizontal, ChimpSpacing.screenMargin)
            .padding(.bottom, ChimpSpacing.l)
        }
        .background(Color(.chimpBackground))
    }
}

/// « On crée ton compte » : rien à faire, c'est la chaîne qui travaille.
struct PasskeyCreatingView: View {
    @Bindable var model: PasskeyOnboardingModel
    let onDone: (String) -> Void
    let onStartOver: () -> Void

    var body: some View {
        VStack(spacing: ChimpSpacing.l) {
            Spacer()
            if let failure = model.failure {
                Text("Your account was not created")
                    .chimpFont(.displayS)
                    .foregroundStyle(.chimpTextPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: failure)
                    .chimpFont(.bodyM)
                    .foregroundStyle(.chimpTextSecondary)
                    .multilineTextAlignment(.center)
                VStack(spacing: ChimpSpacing.m) {
                    ChimpButton("Try again", size: .large) { Task { await model.create() } }
                    ChimpButton("Start over", kind: .link, action: onStartOver)
                }
            } else {
                ChimpySays(text: "Hang on, I'm opening your account...", pose: .head)
                ProgressView().tint(Color(.chimpAccent))
            }
            Spacer()
        }
        .padding(.horizontal, ChimpSpacing.screenMargin)
        .frame(maxWidth: .infinity)
        .background(Color(.chimpBackground))
        .task {
            if case .idle = model.phase { await model.create() }
        }
        .onChange(of: model.createdAccount) { _, account in
            if let account { onDone(account) }
        }
    }
}
