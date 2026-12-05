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
}
