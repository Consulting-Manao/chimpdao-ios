import Foundation
import Testing
@testable import ChimpDAO

/// Étape 4, les écrans : ouvrir un compte **sans carte** sur le téléphone, et la formulation des
/// refus. Ce qui demande la feuille du système et la chaîne se vérifie sur l'appareil.
@MainActor
struct PasskeyOnboardingTests {
    private let account = "CBQLAV2TUVCGRT4ECUIJVAKSP6VHLUGTJRK6RE3M3PXALJ5VTLP25VKA"
    private let other = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"

    private func fleet(head: String?) -> Fleet {
        Fleet(epoch: 1, pocket: FleetTarget(head: nil, history: []), account: FleetTarget(head: head, history: []))
    }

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

    /// Un compte dont le seul signataire est une passkey s'ouvre, sans aucune carte ; le compte précédent n'est pas
    /// perdu : il rejoint les autres comptes ouverts, avec son prénom.
    @Test("Un compte sans carte s'ouvre, écrit sur le téléphone ; le compte précédent rejoint les autres, avec son prénom")
    func anAccountWithNoCardOpens() throws {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: other, cards: [])
        wallet.firstName = "Ana"
        let (session, store) = session(wallet)
        try session.signIn(account: account, passkeys: [signer], firstName: "Léo")

        #expect(session.hasAccount)
        #expect(session.wallet.account?.address == account)
        #expect(session.wallet.account?.cards.isEmpty == true)
        #expect(session.wallet.account?.passkeys?.count == 1)
        #expect(session.wallet.firstName == "Léo")
        #expect(try store.load().account?.address == account, "Écrit sur le téléphone, pas seulement en mémoire")
        #expect(session.wallet.otherAccounts?.first?.address == other)
        #expect(session.wallet.otherAccounts?.first?.firstName == "Ana")
    }

    /// Un compte que ce téléphone connaît déjà revient avec son réglage Face ID et le nom donné à sa
    /// passkey : la chaîne dit qui signe, le téléphone se souvient de comment on l'appelle.
    @Test func aKnownAccountKeepsItsSettingsAndNames() throws {
        var wallet = LocalWallet()
        wallet.disconnectedAccounts = [
            SavedAccount(
                address: account, cards: [],
                passkeys: [SavedPasskey(signer, name: "iPhone de Léo")]
            )
        ]
        let (session, _) = session(wallet)

        try session.signIn(account: account, passkeys: [signer])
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

    /// Un compte ouvert par passkey doit pouvoir se rouvrir ici, sinon la carte serait la seule entrée du parcours. Dans
    /// l'onboarding la passkey a ses propres écrans (« I already have one »). Un réseau où aucun compte à passkey ne peut
    /// naître n'en a aucun à rouvrir : lien caché. Tant que la flotte n'a pas répondu, rien n'est proposé ni ne s'ouvre.
    /// Une app en retard sur la chaîne ne crée plus de compte, mais rouvre encore le sien : la connexion ne signe aucun code.
    @Test("« + Add an account » propose la passkey dès que la flotte publie une tête de compte, même plus récente que l'app ; la création demande la tête livrée")
    func passkeyAvailability() async {
        #expect(OnboardingModel.offersPasskeySignIn(mode: .addAccount, networkHasPasskeyAccounts: true))
        #expect(!OnboardingModel.offersPasskeySignIn(mode: .onboarding, networkHasPasskeyAccounts: true))
        #expect(!OnboardingModel.offersPasskeySignIn(mode: .addAccount, networkHasPasskeyAccounts: false))

        let model = addAccountModel(LocalWallet())
        #expect(!model.canSignInWithPasskey)
        await model.signInWithPasskey()
        #expect(model.passkey == nil, "Aucune feuille du système n'a été ouverte : le bouton caché n'est pas la seule barrière")

        let published = ChimpNetworkConfig.testnet.contracts.accountCode
        #expect(PasskeyAvailability.canCreate(fleet: fleet(head: published.head), published: published))
        #expect(!PasskeyAvailability.canCreate(fleet: fleet(head: nil), published: published), "Le lien reste caché, plutôt que montré puis refusé")
        #expect(!PasskeyAvailability.canCreate(fleet: fleet(head: published.history[0]), published: published), "Une autre tête sur la chaîne : caché aussi")

        model.setPasskeyAvailability(fleet(head: String(repeating: "66", count: 32)))
        #expect(model.canSignInWithPasskey && !model.canCreateWithoutCard, "Une tête publiée depuis cette version de l'app")
        model.setPasskeyAvailability(fleet(head: nil))
        #expect(!model.canSignInWithPasskey)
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

    // MARK: Les mots d'un échec

    /// Une feuille fermée par la personne n'est pas une panne : à la création le texte dit que rien n'a été créé, à la
    /// connexion il ne parle pas de création. Un refus de la chaîne garde sa phrase, connexion ou pas. La passkey du compte
    /// déjà affiché est un refus expliqué, pas un écran qui disparaît sans un mot.
    @Test("Ce que l'écran dit selon l'échec : fermeture sans alarme, refus de la chaîne gardé, passkey du compte ouvert expliquée")
    func whatTheScreenSaysPerFailure() {
        let cancelled = PasskeyError(fault: .cancelled, reason: "x")
        #expect(PasskeyOnboardingModel.wording(cancelled).contains("Nothing was created"))
        #expect(!PasskeyOnboardingModel.signInWording(cancelled).contains("created"))

        #expect(PasskeyOnboardingModel.wording(PasskeyBirthError.wasmNotRecognised("6907d84f")).contains("Update the app"))
        #expect(PasskeyOnboardingModel.signInWording(PasskeySignInError.notOnThatAccount(account: account)).contains(account))

        #expect(PasskeyOnboardingModel.alreadyOpenWording.contains("already in"))
    }
}
