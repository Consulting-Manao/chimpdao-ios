import Foundation
import Testing
@testable import ChimpDAO

/// Étape 4, les écrans : ouvrir un compte **sans carte** sur le téléphone, et la formulation des
/// refus. Ce qui demande la feuille du système et la chaîne se vérifie sur l'appareil.
@MainActor
struct PasskeyOnboardingTests {
    private let account = "CBQLAV2TUVCGRT4ECUIJVAKSP6VHLUGTJRK6RE3M3PXALJ5VTLP25VKA"
    private let other = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"

    private func session(_ wallet: LocalWallet = LocalWallet()) -> (AppSession, InMemoryLocalWalletStore) {
        let store = InMemoryLocalWalletStore(wallet)
        return (AppSession(store: store, config: .testnet), store)
    }

    private var signer: PasskeySigner {
        PasskeySigner(
            publicKey: PasskeyCoreTests.key,
            credentialID: PasskeyCoreTests.credentialID,
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
    }

    // MARK: Ouvrir un compte sans carte

    /// Un compte dont le seul signataire est une passkey s'ouvre, sans aucune carte.
    @Test func anAccountWithNoCardOpens() throws {
        let (session, store) = session()
        try session.signIn(account: account, passkeys: [signer], firstName: "Léo")

        #expect(session.hasAccount)
        #expect(session.wallet.account?.address == account)
        #expect(session.wallet.account?.cards.isEmpty == true)
        #expect(session.wallet.account?.passkeys?.count == 1)
        #expect(session.wallet.firstName == "Léo")
        // Et c'est bien écrit sur le téléphone, pas seulement en mémoire.
        #expect(try store.load().account?.address == account)
    }

    /// Le compte précédent n'est pas perdu : il rejoint les autres comptes ouverts, avec son prénom.
    @Test func thePreviousAccountMovesToTheOthers() throws {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: other, cards: [])
        wallet.firstName = "Ana"
        let (session, _) = session(wallet)

        try session.signIn(account: account, passkeys: [signer], firstName: "Léo")
        #expect(session.wallet.account?.address == account)
        #expect(session.wallet.otherAccounts?.first?.address == other)
        #expect(session.wallet.otherAccounts?.first?.firstName == "Ana")
    }

    /// Un compte que ce téléphone connaît déjà revient avec son réglage Face ID et le nom donné à sa
    /// passkey : la chaîne dit qui signe, le téléphone se souvient de comment on l'appelle.
    @Test func aKnownAccountKeepsItsSettingsAndNames() throws {
        var wallet = LocalWallet()
        wallet.disconnectedAccounts = [
            SavedAccount(
                address: account, cards: [], opensWithFaceID: true,
                passkeys: [SavedPasskey(signer, name: "iPhone de Léo")]
            )
        ]
        let (session, _) = session(wallet)

        try session.signIn(account: account, passkeys: [signer])
        #expect(session.wallet.account?.opensWithFaceID == true)
        #expect(session.wallet.account?.passkeys?.first?.name == "iPhone de Léo")
        // Il n'est plus dans les comptes fermés.
        #expect(session.wallet.disconnectedAccounts == nil)
    }

    /// Un paiement en cours bloque le changement de compte, comme pour une carte.
    @Test func aPendingPaymentBlocksTheSwitch() throws {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: other, cards: [])
        wallet.pendingSend = PendingSend(
            trace: PaymentTrace(
                token: "t", from: other, destination: account, units: 1, nonce: 1,
                preparedAtLedger: 1, expirationLedger: 121
            ),
            recipient: account, recipientName: nil, drawerTitle: "Main account",
            asset: "usdc", amount: 1, signedAt: .distantPast
        )
        let (session, _) = session(wallet)

        #expect(throws: AppSession.SettingsError.pendingPayment) {
            try session.signIn(account: account, passkeys: [signer])
        }
    }

    // MARK: Le parcours

    @Test func theNameStepNeedsAName() {
        let (session, _) = session()
        let model = PasskeyOnboardingModel(session: session, authenticator: MockPasskeyAuthenticator())
        #expect(!model.canContinueFromName)
        model.firstName = "   "
        #expect(!model.canContinueFromName)
        model.firstName = "  Léo "
        #expect(model.canContinueFromName)
        #expect(model.trimmedFirstName == "Léo")
    }

    /// Une feuille fermée par la personne n'est pas une panne : le texte le dit, sans alarmer.
    @Test func cancellingIsNotAnError() {
        let wording = PasskeyOnboardingModel.wording(PasskeyError(fault: .cancelled, reason: "x"))
        #expect(wording.contains("Nothing was created"))
    }

    /// Chaque faute a sa formulation, et aucune ne montre un code nu.
    @Test(arguments: [PasskeyFault.cancelled, .timeout, .unsupported, .invalid])
    func everyFaultIsWorded(fault: PasskeyFault) {
        let wording = PasskeyOnboardingModel.wording(PasskeyError(fault: fault, reason: "the reason"))
        #expect(!wording.isEmpty)
        #expect(!wording.contains("PasskeyError"))
    }

    /// Un refus de la chaîne garde sa phrase à lui.
    @Test func aChainRefusalKeepsItsWording() {
        let wording = PasskeyOnboardingModel.wording(PasskeyBirthError.noAccountHead)
        #expect(wording.contains("has not published account code"))
    }

    /// Le modèle commence au repos et ne travaille pas tant qu'on ne lui demande rien.
    @Test func theModelStartsIdle() {
        let (session, _) = session()
        let model = PasskeyOnboardingModel(session: session, authenticator: MockPasskeyAuthenticator())
        #expect(model.phase == .idle)
        #expect(!model.isWorking)
        #expect(model.failure == nil)
        #expect(model.createdAccount == nil)
    }

    // MARK: Rouvrir un compte depuis « + Add an account » (I6)

    private func addAccountModel(_ wallet: LocalWallet, mode: OnboardingModel.Mode = .addAccount) -> OnboardingModel {
        let (session, _) = session(wallet)
        return OnboardingModel(
            session: session, reader: MockChipReader(scenario: .infineon, delay: .zero),
            service: MockOnboardingService(scenario: .member, delay: .zero), signer: MockChipSigner(delay: .zero),
            mode: mode, passkeyAuthenticator: MockPasskeyAuthenticator(),
            makeSetup: { _ in throw CancellationError() }
        )
    }

    /// Un compte ouvert par passkey doit pouvoir se rouvrir ici, sinon la carte serait la seule
    /// entrée du parcours — et donc l'entrée « normale ».
    @Test func addingAnAccountOffersThePasskey() {
        #expect(OnboardingModel.offersPasskeySignIn(mode: .addAccount, networkHasPasskeyAccounts: true))
    }

    /// Dans l'onboarding, la passkey a ses propres écrans (« I already have one ») : pas sur A2.
    @Test func theOnboardingReadingScreenDoesNotOfferIt() {
        #expect(!OnboardingModel.offersPasskeySignIn(mode: .onboarding, networkHasPasskeyAccounts: true))
    }

    /// Un réseau où aucun compte à passkey ne peut naître n'en a aucun à rouvrir : lien caché, plutôt
    /// qu'un bouton qui ne mène nulle part (le mainnet aujourd'hui).
    @Test func aNetworkWithoutPasskeyAccountsOffersNothing() {
        #expect(!OnboardingModel.offersPasskeySignIn(mode: .addAccount, networkHasPasskeyAccounts: false))
    }

    /// Et tant que la flotte n'a pas répondu, rien n'est proposé : on ne devine pas.
    @Test func nothingIsOfferedBeforeTheFleetAnswers() {
        #expect(!addAccountModel(LocalWallet()).canSignInWithPasskey)
    }

    /// Et tant que rien n'est proposé, rien ne s'ouvre : le bouton caché n'est pas la seule barrière.
    @Test func askingBeforeTheFleetAnswersDoesNothing() async {
        let model = addAccountModel(LocalWallet())
        await model.signInWithPasskey()
        #expect(model.passkey == nil, "Aucune feuille du système n'a été ouverte")
    }

    /// Le tap efface le refus précédent de la passkey : un seul message à la fois.
    @Test func scanningClearsThePasskeyRefusal() async {
        let model = addAccountModel(LocalWallet(tourSeen: true), mode: .onboarding)
        model.startWithoutCard()
        await model.passkey?.signIn()
        #expect(model.passkey?.failure != nil, "Le faux authentificateur n'a rien à proposer : c'est un refus")
        await model.scan()
        #expect(model.passkey?.failure == nil)
    }

    // MARK: Les mots d'une connexion

    /// « Rien n'a été créé » est faux quand on se connecte : la formulation est à part.
    @Test func cancellingASignInDoesNotTalkAboutCreating() {
        let wording = PasskeyOnboardingModel.signInWording(PasskeyError(fault: .cancelled, reason: "x"))
        #expect(!wording.contains("created"))
        #expect(!wording.isEmpty)
    }

    /// Un refus de la chaîne garde sa phrase, connexion ou pas.
    @Test func aChainRefusalSurvivesTheSignInWording() {
        let wording = PasskeyOnboardingModel.signInWording(PasskeySignInError.notOnThatAccount(account: account))
        #expect(wording.contains(account))
    }

    @Test(arguments: [PasskeyFault.cancelled, .timeout, .unsupported, .invalid])
    func everySignInFaultIsWorded(fault: PasskeyFault) {
        let wording = PasskeyOnboardingModel.signInWording(PasskeyError(fault: fault, reason: "the reason"))
        #expect(!wording.isEmpty)
        #expect(!wording.contains("PasskeyError"))
    }

    /// La passkey du compte déjà affiché : un refus expliqué, pas un écran qui disparaît sans un mot.
    @Test func thePasskeyOfTheOpenAccountIsRefusedOutLoud() {
        let wording = PasskeyOnboardingModel.alreadyOpenWording
        #expect(wording.contains("already in"))
    }
}
