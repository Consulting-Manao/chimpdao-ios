import Foundation
import Testing
import stellarsdk
@testable import ChimpDAO

/// Retirer une carte (G6), carte perdue (G7), dernière carte (G5) : `account.remove_card(clé)` en ordre 2, comparé au
/// terminal, puis les parcours sur une fausse chaîne (rien ne part).
@MainActor
struct RemoveCardTests {
    private let account = Fixture.otherAccount
    private let passphrase = ChimpNetworkConfig.testnet.passphrase
    private let k1 = Fixture.infineonKey
    private let r1 = Fixture.duoxKey

    // MARK: remove_card : valeurs du terminal

    /// Valeurs calculées avec `scBytes` (`env.ts`) et `authPayloadHash` (`chip-auth.ts`) recopiées telles quelles et
    /// exécutées avec `@stellar/stellar-sdk` 17.0.1 (version du `bun.lock` du terminal), le 2026-09-30.
    @Test("remove_card : l'argument (les 65 octets de la clé, scBytes) et le digest de l'entrée du compte (nonce négatif) sont ceux du terminal")
    func removeCardVectors() throws {
        let k1Argument = try #require(CardMembershipClient.removeCardArguments(publicKey: k1).first?.xdrEncoded)
        #expect(k1Argument == "AAAADQAAAEEEeb5mfvncu6xVoGKVzocLBwKb/NstzijZWfKBWxb4F5hIOtp3JqPEZV2k+/wOEQio/Re0SKaFVBmcR9CP+xDUuAAAAA==")
        let r1Argument = try #require(CardMembershipClient.removeCardArguments(publicKey: r1).first?.xdrEncoded)
        #expect(r1Argument == "AAAADQAAAEEEaxfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpZP40Li/hp/m47n60p8D54WK84zV2sxXs7LtkBoN79R9QAAAA==")

        let declared = try DeclaredAuthorization(
            authorizer: account,
            invocation: try SorobanAuth.contractInvocation(
                contract: account, function: "remove_card", arguments: CardMembershipClient.removeCardArguments(publicKey: r1)
            ),
            passphrase: passphrase, expirationLedger: 1120, nonce: -42
        )
        #expect(declared.digest.hexString == "8527f03dcf07c4da31fbf294165f7765e3687fc4896148c8286dc5f992c5ccc0")
    }

    @Test("Qui approuve : G6 la carte elle-même, G7 tous les autres signataires ; carte absente ou dernier signataire refusés")
    func removalApprovers() throws {
        let passkey = PasskeySigner(publicKey: Data([0x04]) + Data(repeating: 9, count: 64), credentialID: Data([1]), relyingPartyIDHash: Data(count: 32))
        let both = Approvers(cards: [k1, r1], passkeys: [passkey])
        #expect(try CardMembershipClient.removalApprovers(both, card: k1, signer: .theCardItself) == Approvers(cards: [k1]))
        #expect(try CardMembershipClient.removalApprovers(both, card: k1, signer: .anotherCard) == Approvers(cards: [r1], passkeys: [passkey]))
        #expect(try CardMembershipClient.removalApprovers(Approvers(cards: [k1], passkeys: [passkey]), card: k1, signer: .anotherCard)
            == Approvers(cards: [], passkeys: [passkey]), "Dernière carte, une passkey reste : retirable")
        #expect(throws: CardMembershipClient.MembershipError.lastCard) {
            try CardMembershipClient.removalApprovers(Approvers(cards: [k1]), card: k1, signer: .anotherCard)
        }
        #expect(throws: CardMembershipClient.MembershipError.notInAccount) {
            try CardMembershipClient.removalApprovers(Approvers(cards: [r1]), card: k1, signer: .theCardItself)
        }
    }

    // MARK: Parcours

    private func session(pending: Bool = false) -> (AppSession, InMemoryLocalWalletStore) {
        var wallet = LocalWallet(
            firstName: "Barth", tourSeen: true,
            account: SavedAccount(address: account, cards: [
                SavedCard(publicKey: k1.hex, chip: "infineon2Go", tokenID: 7, pocket: "CPOCKET7", name: "Banana", color: "banana"),
                SavedCard(publicKey: r1.hex, chip: "duox", tokenID: 913, pocket: "CPOCKET913", name: "Leaf", color: "leaf"),
            ]),
            cardHints: [CardHint(key: k1.hex, account: account, at: .now), CardHint(key: r1.hex, account: account, at: .now)]
        )
        if pending {
            let trace = PaymentTrace(token: "T", from: account, destination: "G", units: 1, nonce: 1, preparedAtLedger: 1, expirationLedger: 121)
            wallet.pendingSend = PendingSend(trace: trace, recipient: "G", recipientName: nil, drawerTitle: "Main account", asset: "XLM", amount: 1, signedAt: .now)
        }
        let store = InMemoryLocalWalletStore(wallet)
        return (AppSession(store: store, config: .testnet), store)
    }

    private func target(_ key: ChipPublicKey, chip: ChipKind, name: String) -> RemovalTarget {
        RemovalTarget(key: key, chip: chip, name: name, color: .banana, number: "0007",
                      walletAmount: "$62.50", walletIsEmpty: false, mainAmount: "$1,320.00")
    }

    private func model(
        _ mode: RemoveCardModel.Mode, removing key: ChipPublicKey? = nil, members: [ChipPublicKey]? = nil,
        passkeys: [PasskeySigner] = [], authenticator: (any PasskeyAuthenticator)? = nil,
        scenario: MockRemoveCardService.Scenario = .success, signer: ChipSigner = MockChipSigner(delay: .zero),
        pending: Bool = false
    ) -> (RemoveCardModel, MockRemoveCardService, InMemoryLocalWalletStore) {
        let (session, store) = session(pending: pending)
        let removed = key ?? k1
        let service = MockRemoveCardService(members: members ?? [k1, r1], passkeys: passkeys, scenario: scenario, delay: .zero)
        let model = RemoveCardModel(
            mode: mode, account: account,
            target: target(removed, chip: removed == r1 ? .duox : .infineon2Go, name: removed == r1 ? "Leaf" : "Banana"),
            session: session, signer: signer, authenticator: authenticator ?? MockPasskeyAuthenticator(), service: service
        )
        return (model, service, store)
    }

    @Test("G6 : PIN de la carte retirée, puis son tap, remove_card, relecture ; le téléphone l'oublie (carte et indice)")
    func removeHappyPath() async {
        let signer = TapSigner(tapped: k1)
        let (model, service, store) = model(.remove, signer: signer)
        #expect(model.usesPIN, "Infineon")
        await model.start()
        #expect(model.isShowingPINSheet)
        model.pinEntered("1234")
        #expect(model.isShowingTapSheet)
        await model.scan()
        #expect(signer.accepted == [[k1]], "Seule la carte retirée peut signer (terminal)")
        #expect(signer.pins == ["1234"])
        #expect(model.screen == .done)
        #expect(service.submitCount == 1)
        #expect(store.wallet.account?.cards.map(\.publicKey) == [r1.hex])
        #expect(store.wallet.cardHints.map(\.key) == [r1.hex])
    }

    @Test("G7 : n'importe quelle autre carte signe ; la carte perdue n'est pas acceptée")
    func lostHappyPath() async {
        let signer = TapSigner(tapped: r1)
        let (model, service, store) = model(.lost, removing: k1, signer: signer)
        await model.start()
        // Seule autre carte : une DUOX, sans PIN.
        #expect(!model.usesPIN)
        #expect(model.isShowingTapSheet)
        await model.scan()
        #expect(signer.accepted == [[r1]])
        #expect(model.signerName == "Leaf")
        #expect(model.screen == .done)
        #expect(service.submitCount == 1)
        #expect(store.wallet.account?.cards.map(\.publicKey) == [r1.hex])
    }

    @Test("G5 : dernière carte → refusé avant tout tap, rien n'est lu ni signé ; le #303 (LastCard) du terminal le dit aussi à l'envoi, retour à la revue")
    func lastCard() async {
        let signer = TapSigner(tapped: k1)
        let (model, service, _) = model(.remove, members: [k1], signer: signer)
        await model.start()
        #expect(model.isShowingLastCard)
        #expect(!model.isShowingPINSheet && !model.isShowingTapSheet)
        #expect(signer.accepted.isEmpty)
        #expect(service.submitCount == 0)

        // Le compte a changé entre la lecture et l'envoi : #303 à l'envoi, rien d'enregistré.
        let (atSubmit, _, store) = self.model(.remove, scenario: .lastCardAtSubmit, signer: TapSigner(tapped: k1))
        await atSubmit.start()
        atSubmit.pinEntered("1234")
        await atSubmit.scan()
        #expect(atSubmit.screen == .review)
        #expect(atSubmit.isShowingLastCard)
        #expect(store.wallet.account?.cards.count == 2)

        #expect(CardMembershipClient.isLastCardRefusal(.simulationFailed("HostError: Error(Contract, #303)")))
        #expect(CardMembershipClient.isLastCardRefusal(.transactionFailed(hash: "h", detail: "LastCard")))
        #expect(!CardMembershipClient.isLastCardRefusal(.simulationFailed("HostError: Error(Contract, #301)")))
        #expect(!CardMembershipClient.isLastCardRefusal(.notConfirmed(hash: "h")))
    }

    @Test("G7 : la dernière carte perdue, une passkey reste : la passkey approuve seule, sans tap ; le téléphone l'oublie")
    func lostLastCardWithPasskey() async {
        let passkeys = SoftwarePasskeys()
        let passkey = passkeys.signer()
        let signer = TapSigner(tapped: k1)
        let (model, service, store) = model(.lost, removing: k1, members: [k1], passkeys: [passkey], authenticator: passkeys, signer: signer)
        await model.start()
        #expect(!model.isShowingLastCard, "Une passkey garde le compte : pas de G5")
        #expect(!model.isChoosingApprover && !model.isShowingPINSheet && !model.isShowingTapSheet, "Rien à choisir ni à taper")
        #expect(passkeys.signedWith == [passkey.publicKey])
        #expect(signer.accepted.isEmpty)
        #expect(model.screen == .done)
        #expect(model.signerName == Approval.passkeyName)
        #expect(service.submitCount == 1)
        #expect(store.wallet.account?.cards.contains { $0.publicKey == k1.hex } == false)
    }

    @Test("G7 avec une autre carte et une passkey : le choix, puis « A card » mène au tap habituel")
    func lostCardChoice() async {
        let passkeys = SoftwarePasskeys()
        let (model, _, _) = model(.lost, removing: k1, passkeys: [passkeys.signer()], authenticator: passkeys, signer: TapSigner(tapped: r1))
        await model.start()
        #expect(model.isChoosingApprover)
        model.chooseCard()
        #expect(!model.isChoosingApprover && model.isShowingTapSheet)
        await model.scan()
        #expect(model.screen == .done)
        #expect(passkeys.signedWith.isEmpty)
    }

    @Test("Paiement en attente : refusé, rien ne part")
    func refusedWhilePending() async {
        let (model, service, _) = model(.remove, pending: true)
        await model.start()
        #expect(model.problem?.kind == .pendingPayment)
        #expect(!model.isShowingPINSheet && !model.isShowingTapSheet)
        #expect(service.submitCount == 0)
    }

    @Test("G6 : une autre carte tapée → refusée sans PIN ni signature ; G7 : la carte perdue tapée → refusée")
    func wrongCards() async {
        let (remove, removeService, _) = model(.remove, signer: TapSigner(tapped: r1))
        await remove.start()
        remove.pinEntered("1234")
        await remove.scan()
        #expect(remove.problem?.kind == .notTheCard)
        #expect(remove.screen == .review)
        #expect(removeService.submitCount == 0)

        let (lost, lostService, _) = model(.lost, removing: k1, signer: TapSigner(tapped: k1))
        await lost.start()
        await lost.scan()
        #expect(lost.problem?.kind == .isTheLostCard)
        #expect(lostService.submitCount == 0)

        let stranger = try! ChipPublicKey(Data(repeating: 0x04, count: 1) + Data(repeating: 0x09, count: 64))
        let (other, _, _) = model(.lost, removing: k1, signer: TapSigner(tapped: stranger))
        await other.start()
        await other.scan()
        #expect(other.problem?.kind == .notAMember)
    }

    @Test("PIN faux : retour au pavé avec les essais restants, rien n'est envoyé")
    func wrongPIN() async {
        let (model, service, _) = model(.remove, signer: MockChipSigner(outcome: .failure(.wrongPIN(retriesLeft: 2)), delay: .zero))
        await model.start()
        model.pinEntered("0000")
        await model.scan()
        #expect(model.isShowingPINSheet)
        #expect(model.pinState == .wrong(triesLeft: 2))
        #expect(service.submitCount == 0)
    }

    @Test("DUOX retirée : pas de PIN, tap direct")
    func duoxWithoutPIN() async {
        let (model, _, _) = model(.remove, removing: r1, signer: TapSigner(tapped: r1))
        #expect(!model.usesPIN)
        await model.start()
        #expect(model.isShowingTapSheet)
        await model.scan()
        #expect(model.screen == .done)
    }

    @Test("Réseau à l'envoi : « Try again » renvoie la même signature ; une fois retirée, plus rien ne part")
    func networkThenRetry() async {
        let (model, service, store) = model(.remove, scenario: .networkWhileRemoving, signer: TapSigner(tapped: k1))
        await model.start()
        model.pinEntered("1234")
        await model.scan()
        guard case .failed(.removing, let problem) = model.phase else {
            Issue.record("Échec attendu à l'envoi")
            return
        }
        #expect(problem.kind == .network)
        await model.run()
        #expect(model.screen == .done)
        #expect(service.submitCount == 2)
        await model.run()
        #expect(service.submitCount == 2, "Déjà retirée : rien n'est renvoyé")
        #expect(store.wallet.account?.cards.count == 1)
    }

    @Test("Envoyé mais encore listée : « Check again », rien n'est enregistré sur le téléphone")
    func notConfirmed() async {
        let (model, _, store) = model(.remove, scenario: .notConfirmedYet, signer: TapSigner(tapped: k1))
        await model.start()
        model.pinEntered("1234")
        await model.scan()
        guard case .failed(.confirming, let problem) = model.phase else {
            Issue.record("Échec attendu à la confirmation")
            return
        }
        #expect(problem.kind == .notConfirmed)
        #expect(store.wallet.account?.cards.count == 2)
    }

    @Test("Réseau avant le tap : message, rien n'est lu ni signé")
    func networkBeforeTap() async {
        let signer = TapSigner(tapped: k1)
        let (model, _, _) = model(.remove, scenario: .networkBeforeTap, signer: signer)
        await model.start()
        model.pinEntered("1234")
        await model.scan()
        #expect(model.problem?.kind == .network)
        #expect(signer.accepted.isEmpty)
    }
}
