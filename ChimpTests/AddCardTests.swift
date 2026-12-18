import Foundation
import Testing
import stellarsdk
@testable import ChimpDAO

/// Ajouter une carte : `add_card` (ordre 2) comparé au terminal, puis les parcours G1 → G3
/// (Wallet) et A8 → A9 (rejoindre) sur une fausse chaîne.
struct AddCardTests {
    private let account = Fixture.otherAccount
    private let passphrase = ChimpNetworkConfig.testnet.passphrase
    private let k1 = Fixture.infineonKey
    private let r1 = Fixture.duoxKey

    // MARK: add_card : valeurs du terminal

    /// Valeurs calculées avec les fonctions de `chip-auth.ts` (`scCardSigner`, `authPayloadHash`) recopiées telles quelles
    /// et exécutées avec `@stellar/stellar-sdk` 17.0.1 (version du `bun.lock` du terminal), le 2026-09-30.
    @Test("add_card : l'argument CardSigner { curve, key } et le digest de l'entrée du compte (nonce 7) sont ceux du terminal")
    func addCardVectors() throws {
        let k1Argument = try #require(CardMembershipClient.addCardArguments(publicKey: k1, curve: .secp256k1).first?.xdrEncoded)
        #expect(k1Argument == "AAAAEQAAAAEAAAACAAAADwAAAAVjdXJ2ZQAAAAAAABAAAAABAAAAAQAAAA8AAAAJU2VjcDI1NmsxAAAAAAAADwAAAANrZXkAAAAADQAAAEEEeb5mfvncu6xVoGKVzocLBwKb/NstzijZWfKBWxb4F5hIOtp3JqPEZV2k+/wOEQio/Re0SKaFVBmcR9CP+xDUuAAAAA==")
        let r1Argument = try #require(CardMembershipClient.addCardArguments(publicKey: r1, curve: .p256).first?.xdrEncoded)
        #expect(r1Argument == "AAAAEQAAAAEAAAACAAAADwAAAAVjdXJ2ZQAAAAAAABAAAAABAAAAAQAAAA8AAAAJU2VjcDI1NnIxAAAAAAAADwAAAANrZXkAAAAADQAAAEEEaxfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpZP40Li/hp/m47n60p8D54WK84zV2sxXs7LtkBoN79R9QAAAA==")

        let declared = try DeclaredAuthorization(
            authorizer: account,
            invocation: try SorobanAuth.contractInvocation(
                contract: account, function: "add_card", arguments: CardMembershipClient.addCardArguments(publicKey: k1, curve: .secp256k1)
            ),
            passphrase: passphrase, expirationLedger: 1120, nonce: 7
        )
        #expect(declared.digest.hexString == "e268d88b577c277aa14d0c649b7c61d2577b9a54caa860d0eea817bcb5267d25")
    }

    // MARK: G1 → G3 (Wallet)

    @Test("Wallet : lire la nouvelle carte, nom, confirmation, nouveau PIN puis tap tout seul (SET PIN + set_owner), code, une carte du compte (add_card), G3")
    func walletHappyPath() async throws {
        let (session, store) = walletSession()
        let service = MockAddCardService(delay: .zero)
        let signer = RecordingSigner()
        let model = AddCardModel(entry: .wallet(account: account), session: session,
                                 reader: MockChipReader(scenario: .infineon, delay: .zero), signer: signer, service: service)
        #expect(model.screen == .tapNew)
        #expect(model.cardColor == .jungle, "Couleur par défaut : une que le compte n'utilise pas encore (la carte n°7 est Banana)")

        await model.scanNewCard()
        #expect(model.screen == .nameCard)
        #expect(model.pinMode == .choose)
        #expect(model.cardNumber == "0913")
        model.cardName = "Leaf"
        // Une pastille de couleur touchée : le dessin, choisi par défaut, ne l'est plus.
        model.cardColor = .leaf
        model.usesCardDesign = false
        model.continueFromCard()
        #expect(model.screen == .confirm, "La confirmation vient avant le PIN")
        #expect(model.confirmLeadsToPIN)
        model.openTapSheet()
        #expect(model.screen == .pin)
        #expect(!model.isShowingTapSheet)
        model.pinCompleted("1234")
        model.pinCompleted("1234")
        #expect(model.isShowingTapSheet, "PIN confirmé : la feuille du tap s'ouvre, sans écran ni bouton de plus")
        #expect(model.screen == .pin)
        await model.scanNewCardToSign()
        #expect(signer.newPINs == ["1234"])
        #expect(signer.calls.last?.expectedKey == k1)
        #expect(model.screen == .unlockCode)
        #expect(model.unlockCode != nil)
        model.acknowledgeUnlockCode()
        #expect(model.screen == .member)
        #expect(model.unlockCode == nil)

        #expect(model.memberUsesPIN)
        model.startMemberStep()
        #expect(model.isShowingMemberPINSheet)
        model.memberPINEntered("4321")
        #expect(model.isShowingMemberTapSheet)
        await model.scanMember()
        #expect(signer.calls.last?.pin == "4321")
        #expect(signer.calls.last?.expectedKey == r1, "Seules les cartes du compte peuvent dire oui")
        #expect(model.screen == .done)
        #expect(service.linkCount == 1 && service.addCount == 1)
        #expect(model.cardCount == 2)

        let saved = try #require(store.wallet.account?.cards.first { $0.publicKey == k1.hex })
        #expect(saved == SavedCard(publicKey: k1.hex, chip: "infineon2Go", tokenID: 913, pocket: MockAddCardService.pocket(for: k1), name: "Leaf", color: "leaf", usesDesign: false), "La couleur choisie est écrite : la carte la garde")
        #expect(store.wallet.hint(for: k1) == account, "Une carte ajoutée n'a que son indice pour retrouver son compte")
        #expect(store.wallet.account?.cards.count == 2)

        // Historique (session « Activity ») : la carte entrée, avec la carte du compte qui a dit oui.
        let rows = session.activity.activity(of: account).records
        #expect(rows.count == 1)
        #expect(rows.first?.event == .cardAdded)
        #expect(rows.first?.cardKey == k1.hex)
        #expect(rows.first?.approvedBy == r1.hex)
        #expect(rows.first?.isLocal == true)
        #expect(rows.first?.id == "stellar:\(rows.first?.hash ?? "")")
    }

    @Test("Plusieurs cartes dans le compte : on choisit d'abord celle qui dit oui ; PIN et tap sont pour elle seule")
    func chooseTheMemberCard() async throws {
        let jungleKey = "04" + String(repeating: "ab", count: 64)
        let store = InMemoryLocalWalletStore(LocalWallet(
            firstName: "Barth", tourSeen: true,
            account: SavedAccount(address: account, cards: [
                SavedCard(publicKey: r1.hex, chip: "infineon2Go", tokenID: 7, pocket: "CPOCKET7", name: "Banana", color: "banana"),
                SavedCard(publicKey: jungleKey, chip: "duox", tokenID: 8, pocket: "CPOCKET8", name: "Jungle", color: "jungle"),
            ])
        ))
        let service = MockAddCardService(delay: .zero)
        let signer = TapSigner(tapped: r1, newCard: k1)
        let model = AddCardModel(entry: .wallet(account: account), session: AppSession(store: store, config: .testnet),
                                 reader: MockChipReader(scenario: .infineonWithPIN, delay: .zero), signer: signer, service: service)
        await model.scanNewCard()
        model.cardName = "Leaf"
        model.continueFromCard()
        model.openTapSheet()
        model.pinCompleted("1234")
        await model.scanNewCardToSign()
        #expect(model.screen == .member)

        #expect(model.memberCandidates.map(\.name) == ["Banana", "Jungle"], "Jamais la nouvelle carte")
        #expect(model.needsMemberChoice)
        model.startMemberStep()
        #expect(!model.isShowingMemberPINSheet && !model.isShowingMemberTapSheet, "Rien avant le choix")

        // Jungle (DUOX) choisie : pas de PIN ; mais c'est Banana qui est tapée → refus, rien d'envoyé.
        model.chooseMember(jungleKey)
        #expect(model.expectedMemberName == "Jungle")
        #expect(model.expectedMemberColor == .jungle)
        #expect(!model.memberUsesPIN)
        await model.scanMember()
        #expect(model.problem?.kind == .notTheChosenCard("Jungle"))
        #expect(service.addCount == 0)

        // Banana choisie : son PIN, puis le tap de Banana.
        model.chooseMember(r1.hex)
        #expect(model.problem == nil)
        #expect(model.memberUsesPIN)
        model.startMemberStep()
        #expect(model.isShowingMemberPINSheet)
        model.memberPINEntered("4321")
        await model.scanMember()
        #expect(signer.accepted.last == [r1], "Seule la carte choisie est acceptée")
        #expect(signer.pins == ["4321"])
        #expect(model.screen == .done)
    }

    @Test("Nouvelle carte refusée : déjà dans le compte, dans un autre compte, jamais enregistrée, sans clé ; on reste sur G1 ; l'annulation ne dit rien")
    func refusedNewCards() async {
        let cases: [(MockChipReader.Scenario, MockAddCardService.Scenario, AddCardProblem.Kind?)] = [
            (.infineon, .alreadyInAccount, .alreadyInAccount), (.infineon, .otherAccount, .otherAccount),
            (.infineon, .notEnrolled, .notAChimpCard), (.noKey, .success, .notAChimpCard), (.cancelled, .success, nil),
        ]
        for (reader, scenario, kind) in cases {
            let model = AddCardModel(entry: .wallet(account: account), session: walletSession().0,
                                     reader: MockChipReader(scenario: reader, delay: .zero), signer: RecordingSigner(),
                                     service: MockAddCardService(scenario: scenario, delay: .zero))
            await model.scanNewCard()
            #expect(model.problem?.kind == kind, "\(reader) / \(scenario)")
            #expect(model.screen == .tapNew)
        }
    }

    @Test("DUOX : pas de PIN, le tap signe sans PIN, pas de code de déblocage")
    func duoxNewCard() async {
        let service = MockAddCardService(delay: .zero)
        service.members = [k1]
        let signer = RecordingSigner()
        let model = AddCardModel(entry: .wallet(account: account), session: walletSession().0,
                                 reader: MockChipReader(scenario: .duox, delay: .zero), signer: signer, service: service)
        await model.scanNewCard()
        #expect(model.pinMode == .none)
        model.cardName = "Pinky"
        model.continueFromCard()
        #expect(model.screen == .confirm)
        model.openTapSheet()
        await model.scanNewCardToSign()
        #expect(signer.newPINs.isEmpty)
        #expect(signer.calls.last?.pin == nil)
        #expect(model.screen == .member)
    }

    @Test("La nouvelle carte tapée à la place d'une carte du compte : refus (« a card can't invite itself »), rien d'envoyé")
    func newCardCannotVouch() async {
        let service = MockAddCardService(delay: .zero)
        let signer = TapSigner(tapped: k1)
        let model = await atMemberStep(service: service, signer: signer)
        await model.scanMember()
        #expect(model.problem?.kind == .isTheNewCard)
        #expect(model.screen == .member)
        #expect(service.addCount == 0)
    }

    @Test("Réseau pendant add_card : le lien est fait ; la reprise (relecture de la carte) ne demande ni PIN ni tap de la nouvelle carte, seulement add_card")
    func resumeAfterNetworkError() async {
        let service = MockAddCardService(scenario: .networkWhileAdding, delay: .zero)
        let first = await atMemberStep(service: service, signer: RecordingSigner())
        first.memberPIN = "4321"
        await first.scanMember()
        guard case .failed(.admitting, let problem) = first.addingPhase else { Issue.record("expected a failure while admitting"); return }
        #expect(problem.kind == .network)
        #expect(!problem.needsNewTap)
        #expect(service.linkCount == 1)

        // Le téléphone repart de zéro : la Pocket nomme déjà le compte, et la carte a le PIN du premier tap.
        let signer = RecordingSigner()
        let model = AddCardModel(entry: .wallet(account: account), session: walletSession().0,
                                 reader: MockChipReader(scenario: .infineonWithPIN, delay: .zero), signer: signer, service: service)
        await model.scanNewCard()
        #expect(model.addable?.needsLink == false)
        model.cardName = "Leaf"
        model.continueFromCard()
        #expect(model.screen == .confirm)
        #expect(!model.newCardMustSign)
        model.openTapSheet()
        #expect(model.screen == .member)
        model.memberPIN = "4321"
        await model.scanMember()
        #expect(model.screen == .done)
        #expect(service.linkCount == 1, "set_owner n'est envoyé qu'une fois")
        #expect(service.addCount == 2)
        #expect(signer.newPINs.isEmpty)
    }

    /// Revue de sécurité H5-c : une Infineon sans PIN dont la Pocket nomme déjà le compte (provisionnée par l'opérateur avec
    /// `POCKET_OWNER`, ou un essai interrompu) entrait sans être tapée, donc sans PIN. Son tap reste exigé et lui donne un PIN
    /// (SET PIN) ; `set_owner`, déjà fait, n'est pas renvoyé ; puis une carte du compte dit oui.
    @Test("Carte sans PIN dont la Pocket nomme déjà le compte : son tap reste exigé et lui donne un PIN, set_owner n'est pas renvoyé")
    func aPINlessCardAlreadyLinkedGetsItsPIN() async {
        let service = MockAddCardService(delay: .zero)
        service.owner[MockAddCardService.pocket(for: k1)] = account
        let signer = RecordingSigner()
        let model = AddCardModel(entry: .wallet(account: account), session: walletSession().0,
                                 reader: MockChipReader(scenario: .infineon, delay: .zero), signer: signer, service: service)
        await model.scanNewCard()
        #expect(model.addable?.needsLink == false && model.pinMode == .choose)
        model.cardName = "Leaf"
        model.continueFromCard()
        #expect(model.newCardMustSign && model.confirmLeadsToPIN)
        let steps = model.progressScreens
        model.openTapSheet()
        #expect(model.screen == .pin)
        model.pinCompleted("1234")
        model.pinCompleted("1234")
        await model.scanNewCardToSign()
        #expect(signer.newPINs == ["1234"] && signer.calls.last?.expectedKey == k1)
        #expect(model.progressScreens == steps, "« Step 4 of 5 » ne devient pas « 4 of 4 » une fois le PIN donné")
        model.acknowledgeUnlockCode()
        model.startMemberStep()
        model.memberPINEntered("4321")
        await model.scanMember()
        #expect(model.screen == .done)
        #expect(service.linkCount == 0 && service.addCount == 1)
    }

    // MARK: A8 → A9 (rejoindre depuis l'onboarding)

    @Test("Rejoindre : prénom, nom, PIN, une carte du compte (lecture), la nouvelle carte signe, la même carte du compte dit oui, A9")
    func joinHappyPath() async throws {
        let store = InMemoryLocalWalletStore(LocalWallet(tourSeen: true))
        let session = AppSession(store: store, config: .testnet)
        let service = MockAddCardService(delay: .zero)
        let signer = RecordingSigner()
        let newCard = ChipKeyInfo(kind: .infineon2Go, publicKey: k1, pinActive: false)
        let model = AddCardModel(entry: .join, session: session, reader: MockChipReader(scenario: .duox, delay: .zero),
                                 signer: signer, service: service, newCard: newCard, tokenID: 913)
        #expect(model.screen == .firstName)
        model.firstName = "Léo"
        model.continueFromName()
        model.cardName = "Leaf"
        model.continueFromCard()
        #expect(model.screen == .findAccount, "Rejoindre : trouver le compte d'abord")

        await model.scanForAccount()
        #expect(model.account == MockOnboardingService.memberAccount)
        #expect(model.member?.publicKey == r1)
        #expect(model.screen == .confirm)

        model.openTapSheet()
        #expect(model.screen == .pin)
        model.pinCompleted("1234")
        model.pinCompleted("1234")
        await model.scanNewCardToSign()
        model.acknowledgeUnlockCode()
        #expect(model.screen == .member)
        #expect(!model.memberUsesPIN, "La carte lue en A8 est une DUOX")
        model.startMemberStep()
        #expect(model.isShowingMemberTapSheet)
        await model.scanMember()
        #expect(signer.calls.last?.expectedKey == r1)
        #expect(model.screen == .done)
        #expect(store.wallet.account?.address == MockOnboardingService.memberAccount)
        #expect(store.wallet.firstName == "Léo")
        #expect(session.showsOnboarding, "A9 reste affiché jusqu'à « Let's swing »")
        model.finish()
        #expect(!session.showsOnboarding)
    }

    @Test("Rejoindre : la nouvelle carte tapée en A8, ou une carte d'aucun compte : refus, on reste en A8")
    func joinWrongCards() async {
        let newCard = ChipKeyInfo(kind: .infineon2Go, publicKey: k1, pinActive: false)
        let same = AddCardModel(entry: .join, session: AppSession(store: InMemoryLocalWalletStore(), config: .testnet),
                                reader: MockChipReader(scenario: .infineon, delay: .zero), signer: RecordingSigner(),
                                service: MockAddCardService(delay: .zero), newCard: newCard)
        await same.scanForAccount()
        #expect(same.problem?.kind == .isTheNewCard)

        let service = MockAddCardService(delay: .zero)
        service.memberAccount = nil
        let stranger = AddCardModel(entry: .join, session: AppSession(store: InMemoryLocalWalletStore(), config: .testnet),
                                    reader: MockChipReader(scenario: .duox, delay: .zero), signer: RecordingSigner(),
                                    service: service, newCard: newCard)
        await stranger.scanForAccount()
        #expect(stranger.problem?.kind == .notAMember)
        #expect(stranger.account == nil)
    }

    @Test("A3 : « Join » ouvre le parcours pour une carte neuve seulement, et seulement si le service existe")
    func joinFromA3() {
        let choice = CardChoice(kind: .fresh, card: ChipKeyInfo(kind: .infineon2Go, publicKey: k1, pinActive: false), tokenID: 913, pocket: nil, pocketIsEmpty: true)
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
        let withJoin = OnboardingModel(session: session, reader: MockChipReader(delay: .zero), service: MockOnboardingService(delay: .zero),
                                       signer: RecordingSigner(), joinService: MockAddCardService(delay: .zero), makeSetup: { _ in throw CancellationError() })
        withJoin.startJoin(with: choice)
        #expect(withJoin.path.last == .join)
        #expect(withJoin.join != nil)
        withJoin.leaveJoin()
        #expect(withJoin.join == nil)

        let orphan = CardChoice(kind: .orphan(lastKnown: nil), card: choice.card, tokenID: 913, pocket: nil, pocketIsEmpty: nil)
        withJoin.startJoin(with: orphan)
        #expect(withJoin.join == nil, "Une carte orpheline ne rejoint pas (décision du 2026-09-29)")

        let withoutJoin = OnboardingModel(session: session, reader: MockChipReader(delay: .zero), service: MockOnboardingService(delay: .zero),
                                          signer: RecordingSigner(), makeSetup: { _ in throw CancellationError() })
        #expect(!withoutJoin.canJoin)
    }

    // MARK: Aides

    private func walletSession() -> (AppSession, InMemoryLocalWalletStore) {
        let store = InMemoryLocalWalletStore(LocalWallet(
            firstName: "Barth", tourSeen: true,
            account: SavedAccount(address: account, cards: [
                SavedCard(publicKey: r1.hex, chip: "infineon2Go", tokenID: 7, pocket: "CPOCKET7", name: "Banana", color: "banana"),
            ])
        ))
        return (AppSession(store: store, config: .testnet), store)
    }

    @MainActor
    @Test("Main sans carte : sa première carte, la passkey du compte dit oui (G2 sans tap) ; ajoutée et relue")
    func firstCardApprovedByPasskey() async {
        let passkeys = SoftwarePasskeys()
        let passkey = passkeys.signer()
        let service = MockAddCardService(delay: .zero)
        service.members = []
        service.passkeys = [passkey]
        let session = AppSession(store: InMemoryLocalWalletStore(LocalWallet(
            firstName: "Barth", tourSeen: true, account: SavedAccount(address: account, cards: [])
        )), config: .testnet)
        let signer = RecordingSigner()
        let model = AddCardModel(entry: .wallet(account: account), session: session,
                                 reader: MockChipReader(scenario: .infineonWithPIN, delay: .zero), signer: signer,
                                 authenticator: passkeys, service: service)
        await model.scanNewCard()
        model.cardName = "Leaf"
        model.continueFromCard()
        model.openTapSheet()
        model.pinCompleted("1234")
        await model.scanNewCardToSign()
        #expect(model.screen == .member)
        #expect(model.memberRoute == .passkey, "Aucune carte connue : la passkey, avant même la lecture")
        await model.prepareMemberStep()
        #expect(model.memberRoute == .passkey, "Relu sur la chaîne")
        await model.approveMemberWithPasskey()
        #expect(passkeys.signedWith == [passkey.publicKey])
        #expect(model.screen == .done)
        #expect(service.addCount == 1)
        #expect(model.memberName == Approval.passkeyName)
        #expect(model.cardCount == 1)
    }

    /// Parcours Wallet arrêté sur G2, nouvelle carte Infineon avec PIN déjà défini.
    private func atMemberStep(service: MockAddCardService, signer: ChipSigner) async -> AddCardModel {
        let model = AddCardModel(entry: .wallet(account: account), session: walletSession().0,
                                 reader: MockChipReader(scenario: .infineonWithPIN, delay: .zero), signer: signer, service: service)
        await model.scanNewCard()
        model.cardName = "Leaf"
        model.continueFromCard()
        model.openTapSheet()
        model.pinCompleted("1234")
        await model.scanNewCardToSign()
        return model
    }

}

/// Signataire d'Ajouter et de Retirer une carte : la carte « posée » est toujours `tapped`. Il la refuse comme
/// `ChipSigning` quand elle n'est pas acceptée (sans rien lui envoyer d'autre) et garde les listes acceptées et les PIN
/// reçus. `newCard`, si elle est donnée, signe aussi quand on l'attend (le tap de la nouvelle carte, avant celui d'une
/// carte du compte).
final class TapSigner: ChipSigner {
    let tapped: ChipPublicKey
    let newCard: ChipPublicKey?
    private(set) var accepted: [[ChipPublicKey]] = []
    private(set) var pins: [String?] = []

    init(tapped: ChipPublicKey, newCard: ChipPublicKey? = nil) {
        self.tapped = tapped
        self.newCard = newCard
    }

    func sign(digests: [Data], expectedKey: ChipPublicKey, pin: String?) async throws -> [ChipSignedDigest] {
        guard expectedKey == tapped || expectedKey == newCard else { throw ChipError.wrongCard }
        return digests.map { _ in .secp256k1(signature: Data(repeating: 0x11, count: 64)) }
    }

    func sign(digests: [Data], acceptedKeys: [ChipPublicKey], pin: String?) async throws -> CardSignatures {
        accepted.append(acceptedKeys)
        guard acceptedKeys.contains(tapped) else { throw ChipError.cardNotAccepted(tapped: tapped) }
        pins.append(pin)
        return CardSignatures(card: ChipKeyInfo(kind: .infineon2Go, publicKey: tapped, pinActive: true),
                              signatures: try await sign(digests: digests, expectedKey: tapped, pin: pin))
    }

    func readOrSign(digests: [Data], acceptedKeys: [ChipPublicKey]) async throws -> ReadOrSign {
        .signed(try await sign(digests: digests, acceptedKeys: acceptedKeys, pin: nil))
    }

    func setPINAndSign(digests: [Data], expectedKey: ChipPublicKey, newPIN: String) async throws -> PINSetupSignatures {
        PINSetupSignatures(puk: nil, signatures: try await sign(digests: digests, expectedKey: expectedKey, pin: newPIN))
    }

    func verifyPIN(expectedKey: ChipPublicKey, pin: String) async throws {}
}
