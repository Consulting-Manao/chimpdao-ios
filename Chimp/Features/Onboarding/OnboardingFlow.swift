import CoreNFC
import SwiftUI

/// Parcours d'onboarding : A1 (racine), visite, A2, A3, H3. S'affiche tant qu'aucun compte n'est ouvert sur ce téléphone.
struct OnboardingFlow: View {
    @State var model: OnboardingModel
    /// Absent du catalogue : rien ne s'y ouvre d'un autre réseau.
    @Environment(AppLock.self) private var lock: AppLock?
    #if DESIGN_CATALOG
    @State private var isShowingCatalog = false
    #endif

    var body: some View {
        NavigationStack(path: $model.path) {
            WelcomeView(
                onStart: model.start, onWithoutCard: withoutCardAction,
                note: model.crossNetworkNote, onDeveloper: developerAction
            )
                .toolbar(.hidden, for: .navigationBar)
                .swipesBack()
                .task { await model.refreshPasskeyAvailability() }
                .task { [lock] in await model.findAccountFromKnownCards(verifyOwner: { await lock?.verifyOwner() ?? false }) }
                .navigationDestination(for: OnboardingRoute.self) { route in
                    destination(route)
                        .toolbar(.hidden, for: .navigationBar)
                }
        }
        #if DESIGN_CATALOG
        .sheet(isPresented: $isShowingCatalog) {
            NavigationStack { DesignSystemCatalogView() }
        }
        #endif
    }

    /// « Add a passkey too » d'A7, `nil` là où il n'est pas proposé.
    private var addPasskeyAction: (() -> Void)? {
        guard model.offersPasskey else { return nil }
        return { model.startAddPasskey() }
    }

    /// `nil` tant que la flotte ne publie pas de code de compte : le lien reste caché. Il mène aussi à la connexion par
    /// passkey, donc une app trop ancienne pour créer un compte le montre encore (la création refuse alors d'elle-même).
    private var withoutCardAction: (() -> Void)? {
        guard model.networkHasPasskeyAccounts else { return nil }
        return { model.startWithoutCard() }
    }

    @ViewBuilder
    private func destination(_ route: OnboardingRoute) -> some View {
        switch route {
        case .tour:
            TourView(page: $model.tourPage, onNext: model.nextTourPage, onSkip: model.finishTour)
        case .reading:
            CardReadingView(state: model.readingState, isReturning: model.isReturning, onCancel: model.backToWelcome) {
                Task { await model.scan() }
            }
        case .choice(let choice):
            CardChoiceView(
                choice: choice, onStartNewAccount: { model.startNewAccount(with: choice) },
                onJoin: model.canJoin ? { model.startJoin(with: choice) } : nil, onBack: model.backToWelcome
            )
        case .giftCard(let choice):
            GiftCardView(
                model: GiftCardModel(choice: choice, oracle: model.oracle),
                onJoin: model.canJoin ? { model.startJoin(with: choice) } : nil,
                onStartNewAccount: { model.startNewAccount(with: choice) }
            )
        case .notAChimpCard:
            NotAChimpCardView(onTryAnother: model.tryAnotherCard)
        case .passkeyStart:
            if let passkey = model.passkey {
                PasskeyStartView(model: passkey, onBack: model.back, onCreate: model.continueToPasskeyName)
            }
        case .passkeyName:
            if let passkey = model.passkey {
                YourNameView(model: passkey, step: 1, steps: 1, onBack: model.back, onContinue: model.continueFromPasskeyName)
            }
        case .passkeyCreating:
            if let passkey = model.passkey {
                PasskeyCreatingView(model: passkey, onDone: { _ in }, onStartOver: model.startPasskeyOver)
            }
        case .reconnectPIN:
            if let reconnection = model.reconnection {
                ReconnectPINView(
                    model: reconnection, onBack: model.cancelReconnection,
                    onScan: { Task { await model.scanForReconnection() } }, onOtherCard: model.tryAnotherCard
                )
            }
        case .welcomeBack:
            if let reconnection = model.reconnection {
                WelcomeBackView(model: reconnection, onBack: model.cancelReconnection, onFinish: model.finishWelcomeBack)
            }
        case .join:
            if let join = model.join {
                AddCardFlowView(model: join, onExit: model.leaveJoin)
            }
        case .yourName:
            if let setup = model.setup { YourNameView(model: setup, onBack: model.back, onContinue: model.continueFromName) }
        case .nameYourCard:
            if let setup = model.setup { NameYourCardView(model: setup, onBack: model.back, onContinue: model.continueFromCard) }
        case .pickPIN:
            if let setup = model.setup {
                PickPINView(model: setup, onBack: model.back, onContinue: model.continueFromPIN)
                    .modifier(SetupTapSheet(model: setup, onScan: { Task { await model.scanForSetup() } }))
            }
        case .confirmCreate:
            if let setup = model.setup {
                CreateAccountConfirmView(model: setup, onBack: model.back, onCreate: model.confirmCreate)
                    .modifier(SetupTapSheet(model: setup, onScan: { Task { await model.scanForSetup() } }))
            }
        case .unlockCode:
            if let setup = model.setup {
                UnlockCodeView(code: setup.unlockCode, isRehearsal: setup.isRehearsal, isLost: setup.unlockCodeLost,
                               onDone: model.acknowledgeUnlockCode)
            }
        case .creating:
            if let setup = model.setup {
                CreatingAccountView(
                    model: setup, onRetry: setup.retryCreation, onNewTap: model.newTapAfterFailure,
                    onStartOver: model.startOver, onCreated: model.continueAfterCreation
                )
            }
        case .welcome:
            if let setup = model.setup {
                JungleWelcomeView(
                    cardName: setup.trimmedCardName, cardColor: setup.cardColor, hasPIN: setup.pinMode != .none,
                    isRehearsal: setup.isRehearsal, onFinish: model.finishSetup,
                    onAddPasskey: addPasskeyAction
                )
            }
        case .addPasskey:
            if let addPasskey = model.addPasskey {
                PasskeyChangeFlowView(model: addPasskey) { model.leaveAddPasskey(added: $0) }
            }
        #if CHIMP_ADMIN
        case .setupCheck:
            if let setup = model.setup { SetupCheckView(model: setup, onContinue: model.continueAfterCheck) }
        #endif
        }
    }

    /// Roue dentée d'A1 : catalogue et mode admin (Debug et Admin), pour enregistrer une carte avant l'onboarding.
    private var developerAction: (() -> Void)? {
        #if DESIGN_CATALOG
        return { isShowingCatalog = true }
        #else
        return nil
        #endif
    }
}

extension OnboardingModel {
    /// Onboarding branché sur la vraie carte (Core NFC) et le testnet. Sur un appareil sans NFC (simulateur), les
    /// builds Debug et Admin prennent une carte et un réseau factices ; ailleurs, l'erreur « pas de NFC » s'affiche.
    /// `mode` : `.addAccount` pour « + Add an account » (I6).
    static func live(session: AppSession, mode: Mode = .onboarding) -> OnboardingModel {
        #if DESIGN_CATALOG
        if !NFCTagReaderSession.readingAvailable {
            return OnboardingModel(
                session: session, reader: MockChipReader(scenario: .infineon), service: MockOnboardingService(scenario: .fresh),
                signer: MockChipSigner(), joinService: MockAddCardService(), mode: mode,
                makeSetup: { choice in
                    try AccountSetupModel(
                        choice: choice, service: MockAccountSetupService(), creator: AccountCreator(chain: MockAccountCreationChain()),
                        signer: MockChipSigner(), session: session, rehearsal: MockAccountSetupService()
                    )
                }
            )
        }
        #endif
        return OnboardingModel(
            session: session, reader: NFCChipReader(), service: ChainOnboardingService(config: session.config),
            signer: NFCChipSigner(), joinService: ChainAddCardService(config: session.config), oracle: ReflectorPriceOracle.shared, mode: mode,
            makeSetup: { choice in try Self.liveSetup(choice: choice, session: session) }
        )
    }

    /// Cérémonie réelle : NFC, réseau de la session, passkey et compte de frais. En Debug et Admin, la répétition à blanc est proposée en plus.
    private static func liveSetup(choice: CardChoice, session: AppSession) throws -> AccountSetupModel {
        let service = ChainAccountSetupService(config: session.config)
        let creator = AccountCreator(chain: ChainAccountCreation(config: session.config))
        let fees = PasskeyAccountBirth.cardFees(session: session)
        #if CHIMP_ADMIN
        return try AccountSetupModel(
            choice: choice, service: service, creator: creator, signer: NFCChipSigner(), session: session, rehearsal: service, feeSetup: fees
        )
        #else
        return try AccountSetupModel(choice: choice, service: service, creator: creator, signer: NFCChipSigner(), session: session, feeSetup: fees)
        #endif
    }
}
