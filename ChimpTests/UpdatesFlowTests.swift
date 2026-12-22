import Foundation
import Testing
@testable import ChimpDAO

/// Réglages › Updates (étape 3) : la liste (Main account puis chaque wallet de carte, jugés contre la flotte) et le
/// parcours d'une mise à jour sur une fausse chaîne (`MockUpdatesService`) : rien n'est demandé si c'est déjà fait,
/// vérification avant tout, PIN, un tap, relecture, « Check again ».
@MainActor
struct UpdatesFlowTests {
    static let account = Fixture.account
    static let bananaPocket = "CDGFNWFN7ZKU4XDPNXOGDQ4JZ7SZCMXLL3PYFESOCCA2L5DM3ZBCPEKC"
    static let leafPocket = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"
    let k1 = Fixture.infineonKey.hex
    let r1 = Fixture.duoxKey.hex

    private func session(pending: Bool = false, preferences: AppPreferences? = nil) -> AppSession {
        var wallet = LocalWallet(firstName: "Barth", tourSeen: true, account: SavedAccount(address: Self.account, cards: [
            SavedCard(publicKey: k1, chip: "infineon2Go", tokenID: 7, pocket: Self.bananaPocket, name: "Banana", color: "banana"),
            SavedCard(publicKey: r1, chip: "duox", tokenID: 8, pocket: Self.leafPocket, name: "Leaf", color: "leaf"),
        ]))
        if pending {
            let trace = PaymentTrace(token: "C", from: "C", destination: "G", units: 1, nonce: 1, preparedAtLedger: 1, expirationLedger: 2)
            wallet.pendingSend = PendingSend(trace: trace, recipient: "G", recipientName: nil, drawerTitle: "Main account", asset: "XLM", amount: 1, signedAt: .now)
        }
        return AppSession(
            store: InMemoryLocalWalletStore(wallet), config: .testnet,
            preferences: preferences ?? AppPreferences(store: InMemoryPreferencesStore())
        )
    }

    private var cards: [CardBalance] {
        [
            CardBalance(id: k1, number: "0007", name: "Card", color: .jungle, assets: [], pocket: Self.bananaPocket, chip: .infineon2Go),
            CardBalance(id: r1, number: "0008", name: "Card", color: .jungle, assets: [], pocket: Self.leafPocket, chip: .duox),
        ]
    }

    // MARK: Liste

    @Test("Liste : le Main account puis chaque wallet ; noms du téléphone ; le compte en retard, les wallets suivent la flotte")
    func list() async {
        let model = UpdatesModel(session: session(), service: MockUpdatesService(scenario: .accountUpdate, delay: .zero))
        await model.refresh(cards: cards)
        #expect(model.rows.map(\.address) == [Self.account, Self.bananaPocket, Self.leafPocket])
        #expect(model.rows[0].status == .available(from: MockUpdatesService.oldHash(.account), to: MockUpdatesService.headHash(.account)))
        #expect(model.rows[1].status == .managed)
        if case .card(_, let name, let color, let number, _) = model.rows[1].subject {
            #expect(name == "Banana")
            #expect(color == .banana)
            #expect(number == "0007")
        } else {
            Issue.record("expected a card row")
        }
        #expect(model.rows[0].target == UpdateTarget(kind: .account, address: Self.account, wasmHash: MockUpdatesService.headHash(.account)))
        #expect(model.rows[1].target == nil)
        #expect(model.readyCount == 1)
        #expect(model.isReady(Self.account) && !model.isReady(Self.bananaPocket), "Seule la page de Main propose la mise à jour")
    }

    @Test("Autres états de la liste : tout à jour, rien n'est proposé ; une carte Manual en retard s'ouvre (cible pocket) ; Stellar injoignable, la lecture le dit")
    func otherListStates() async {
        let upToDate = UpdatesModel(session: session(), service: MockUpdatesService(scenario: .upToDate, delay: .zero))
        await upToDate.refresh(cards: cards)
        #expect(upToDate.readyCount == 0)
        #expect(!upToDate.isReady(Self.account))

        let manual = UpdatesModel(session: session(), service: MockUpdatesService(scenario: .accountAndCard, manualPockets: [Self.bananaPocket], delay: .zero))
        await manual.refresh(cards: cards)
        #expect(manual.readyCount == 2)
        #expect(manual.rows[1].target?.kind == .pocket)

        let unreachable = UpdatesModel(session: session(), service: MockUpdatesService(scenario: .networkWhileReading, delay: .zero))
        await unreachable.refresh(cards: cards)
        guard case .failed = unreachable.phase else { Issue.record("expected failed, got \(unreachable.phase)"); return }
        #expect(!unreachable.isReady(Self.account), "Rien de proposé sur une lecture ratée")
    }

    @Test("Wallet d'une carte à jour qui doit encore son apply (§6.7) : « Check again » proposé à chaque lecture, même après un relancement, tant qu'il ne passe pas, sans carte ; un wallet qui ne doit rien ne le propose jamais")
    func owedApplyStaysOffered() async throws {
        let service = MockUpdatesService(scenario: .upToDate, manualPockets: [Self.bananaPocket, Self.leafPocket], delay: .zero)
        service.owedApplies = [Self.bananaPocket]
        service.failsApply = true
        let model = UpdatesModel(session: session(), service: service)
        await model.refresh(cards: cards)
        await model.readOwedApply(Self.bananaPocket)
        await model.readOwedApply(Self.leafPocket)
        #expect(model.rows[1].status == .upToDate(hash: MockUpdatesService.headHash(.pocket)))
        #expect(model.rows[1].owesApply == true)
        #expect(model.rows[2].owesApply == false, "Rien de dû : rien de proposé")
        #expect(model.readyCount == 0, "Pas une mise à jour : ni pop-up ni « Update ready »")

        await #expect(throws: UpdateError.applyOwed(transactionHash: nil)) { try await model.finishApply(model.rows[1]) }
        let relaunched = UpdatesModel(session: session(), service: service)
        await relaunched.refresh(cards: cards)
        await relaunched.readOwedApply(Self.bananaPocket)
        #expect(relaunched.rows[1].owesApply == true, "Toujours proposé après un relancement")

        service.failsApply = false
        try await relaunched.finishApply(relaunched.rows[1])
        await relaunched.refresh(cards: cards)
        await relaunched.readOwedApply(Self.bananaPocket)
        #expect(relaunched.rows[1].owesApply == false)
        #expect(service.sendCount == 0, "Sans carte : rien n'est signé")

        let behind = MockUpdatesService(scenario: .accountAndCard, manualPockets: [Self.bananaPocket], delay: .zero)
        behind.owedApplies = [Self.bananaPocket]
        let outdated = UpdatesModel(session: session(), service: behind)
        await outdated.refresh(cards: cards)
        await outdated.readOwedApply(Self.bananaPocket)
        #expect(outdated.rows[1].target != nil)
        #expect(outdated.rows[1].owesApply == nil, "Jamais sur un code plus ancien : l'apply le figerait sur une tête que la carte n'a pas acceptée")
    }

    /// Revue de sécurité H5-b : « à jour » se juge contre le code livré avec l'app. Après une publication plus récente, le
    /// wallet l'est encore pour elle, mais son apply le ferait passer sur un code que sa carte n'a jamais accepté.
    @Test("Un code plus récent que l'app est publié pendant que le wallet doit encore son apply : il n'est plus proposé, et « Check again » d'une page restée ouverte ne le paie pas ; le Main, lui, montre toujours ses passkeys")
    func aNewerReleaseIsNeverAppliedForTheHolder() async throws {
        let service = MockUpdatesService(scenario: .upToDate, manualPockets: [Self.bananaPocket], delay: .zero)
        service.owedApplies = [Self.bananaPocket]
        let model = UpdatesModel(session: session(), service: service)
        await model.refresh(cards: cards)
        await model.readOwedApply(Self.bananaPocket)
        let open = model.rows[1]
        #expect(open.owesApply == true)

        service.newerHead = String(repeating: "44", count: 32)
        try await model.finishApply(open)
        #expect(service.owedApplies == [Self.bananaPocket], "Rien n'est appliqué")
        await model.refresh(cards: cards)
        await model.readOwedApply(Self.bananaPocket)
        #expect(model.rows[1].status == .upToDate(hash: MockUpdatesService.headHash(.pocket)))
        #expect(model.rows[1].owesApply == nil)

        let published = ChimpNetworkConfig.testnet.contracts.accountCode
        let passkeys = MainPasskeysModel(account: Self.account, hasCards: true, published: published, updates: service, service: MockPasskeyChangeService())
        await passkeys.load()
        #expect(passkeys.state == .ready([]))
        let older = MainPasskeysModel(
            account: Self.account, hasCards: true, published: published, updates: MockUpdatesService(scenario: .accountUpdate, delay: .zero), service: MockPasskeyChangeService()
        )
        await older.load()
        #expect(older.state == .needsUpdate, "Un Main sur un code d'avant se met à jour d'abord")
    }

    // MARK: Pop-up du Wallet

    @Test("Pop-up : annoncée une fois par version de ChimpDAO ; « Later » la tait sans masquer la mise à jour ; rien si tout est à jour ou si un paiement attend")
    func announcement() async {
        let preferences = AppPreferences(store: InMemoryPreferencesStore())
        let model = UpdatesModel(session: session(preferences: preferences), service: MockUpdatesService(scenario: .accountUpdate, delay: .zero))
        await model.refresh(cards: cards)
        #expect(model.shouldAnnounce)
        model.announced()
        #expect(!model.shouldAnnounce)
        #expect(preferences.lastUpdateNotice == MockUpdatesService.headHash(.account))

        // Un autre lancement, même version : rien.
        let again = UpdatesModel(session: session(preferences: preferences), service: MockUpdatesService(scenario: .accountUpdate, delay: .zero))
        await again.refresh(cards: cards)
        #expect(!again.shouldAnnounce)

        let postponed = UpdatesModel(session: session(), service: MockUpdatesService(scenario: .accountUpdate, delay: .zero))
        await postponed.refresh(cards: cards)
        postponed.announced()
        postponed.postpone()
        #expect(!postponed.shouldAnnounce)
        #expect(postponed.readyCount == 1, "la ligne des Réglages reste proposée")

        let upToDate = UpdatesModel(session: session(), service: MockUpdatesService(scenario: .upToDate, delay: .zero))
        await upToDate.refresh(cards: cards)
        #expect(!upToDate.shouldAnnounce)

        let pending = UpdatesModel(session: session(pending: true), service: MockUpdatesService(scenario: .accountUpdate, delay: .zero))
        await pending.refresh(cards: cards)
        #expect(!pending.shouldAnnounce)
    }

    // MARK: Parcours

    private func flow(
        _ service: MockUpdatesService, row index: Int = 0, pending: Bool = false, signer: ChipSigner = MockChipSigner(delay: .zero),
        authenticator: (any PasskeyAuthenticator)? = nil
    ) async -> UpdateFlowModel? {
        let session = session(pending: pending)
        let list = UpdatesModel(session: session, service: service)
        await list.refresh(cards: cards)
        let row = list.rows[index]
        guard let target = row.target else { Issue.record("row \(index) has no update"); return nil }
        return UpdateFlowModel(row: row, target: target, session: session, signer: signer, authenticator: authenticator ?? MockPasskeyAuthenticator(), service: service)
    }

    @Test("Main account : n'importe quelle carte du compte signe ; PIN demandé (une Infineon) ; un tap ; envoyée une fois")
    func accountUpdate() async throws {
        let service = MockUpdatesService(scenario: .accountUpdate, delay: .zero)
        let model = try #require(await flow(service))
        #expect(model.pocketCard == nil)
        #expect(model.usesPIN)
        await model.start()
        #expect(Set(model.prepared?.call.approvers.cards.map(\.hex) ?? []) == [k1, r1])
        #expect(model.isShowingPINSheet)
        #expect(model.prepared?.route == .accountHop)
        model.pinEntered("1234")
        await model.scan()
        #expect(model.screen == .done(.updated(transactionHash: String(repeating: "e", count: 64))))
        #expect(service.sendCount == 1)
        #expect(model.signerName == "Banana")
    }

    @Test("Main account avec cartes et passkeys : le choix ; « A passkey » approuve sans PIN ni tap ; envoyée une fois")
    func accountUpdateByPasskey() async throws {
        let passkeys = SoftwarePasskeys()
        let passkey = passkeys.signer()
        let service = MockUpdatesService(
            scenario: .accountUpdate, mainApprovers: Approvers(cards: [Fixture.infineonKey], passkeys: [passkey]), delay: .zero
        )
        let model = try #require(await flow(service, authenticator: passkeys))
        await model.start()
        #expect(model.isChoosingApprover)
        #expect(!model.isShowingPINSheet && !model.isShowingTapSheet)
        await model.choosePasskey()
        #expect(model.screen == .done(.updated(transactionHash: String(repeating: "e", count: 64))))
        #expect(passkeys.signedWith == [passkey.publicKey])
        #expect(service.sendCount == 1)
        #expect(model.signerName == Approval.passkeyName)
    }

    @Test("Déjà fait depuis un autre téléphone : « Already up to date », rien n'est signé")
    func alreadyDone() async throws {
        let service = MockUpdatesService(scenario: .alreadyDone, delay: .zero)
        let model = try #require(await flow(service))
        await model.start()
        #expect(model.screen == .done(.alreadyCurrent))
        #expect(!model.isShowingPINSheet && !model.isShowingTapSheet)
        #expect(service.sendCount == 0)
    }

    @Test("La feuille du PIN reste ouverte trop longtemps, et la mise à jour se fait entre-temps depuis un autre téléphone : au tap, la chaîne est relue, « Already up to date », rien n'est signé ni envoyé une seconde fois")
    func doneElsewhereWhileWaiting() async throws {
        let service = MockUpdatesService(scenario: .accountUpdate, delay: .zero)
        let waiting = try #require(await flow(service))
        let other = try #require(await flow(service))
        await waiting.start()
        #expect(waiting.isShowingPINSheet)
        await other.start()
        other.pinEntered("1234")
        await other.scan()
        #expect(service.sendCount == 1)

        service.preparedHasExpired = true
        waiting.pinEntered("1234")
        await waiting.scan()
        #expect(waiting.screen == .done(.alreadyCurrent))
        #expect(waiting.signerName == nil && !waiting.isShowingTapSheet)
        #expect(service.sendCount == 1)
    }

    @Test("Un paiement attend son issue : rien ne se signe")
    func pendingPayment() async throws {
        let service = MockUpdatesService(scenario: .accountUpdate, delay: .zero)
        let model = try #require(await flow(service, pending: true))
        await model.start()
        #expect(model.problem?.kind == .pendingPayment)
        #expect(!model.isShowingPINSheet)
    }

    @Test("Version absente du réseau : refus avant tout tap, avec une phrase")
    func wasmMissing() async throws {
        let service = MockUpdatesService(scenario: .wasmMissing, delay: .zero)
        let model = try #require(await flow(service))
        await model.start()
        #expect(model.problem?.kind == .refused(.wasmMissing(hash: MockUpdatesService.headHash(.account))))
        #expect(!model.isShowingPINSheet && !model.isShowingTapSheet)
        #expect(service.sendCount == 0)
    }

    @Test("Envoyée mais pas encore relue : « Check again » relit ; un code plus récent publié entre-temps → « mettez l'app à jour », pas une panne ; toujours pas là → retour à la vérification, sans renvoi")
    func notConfirmed() async throws {
        let service = MockUpdatesService(scenario: .notConfirmedYet, delay: .zero)
        let model = try #require(await flow(service))
        await model.start()
        model.pinEntered("1234")
        await model.scan()
        #expect(model.isFailed)
        #expect(model.screen == .updating)
        service.newerHead = String(repeating: "44", count: 32)
        await model.checkAgain()
        let refused = UpdateError.notOffered
        #expect(model.phase == .failed(message: refused.localizedDescription, details: refused.technicalDetails))
        service.newerHead = nil
        await model.checkAgain()
        #expect(model.screen == .review)
        #expect(service.sendCount == 1)
    }

    @Test("Wallet d'une carte Manual : seule cette carte signe")
    func pocketUpdate() async throws {
        let service = MockUpdatesService(scenario: .accountAndCard, manualPockets: [Self.bananaPocket], delay: .zero)
        let model = try #require(await flow(service, row: 1))
        #expect(model.pocketCard?.hex == k1)
        #expect(model.usesPIN)
        await model.start()
        #expect(model.prepared?.route == .pocketUpgrade)
    }

    // MARK: Politique

    @Test("Politique : proposée seulement sur le dernier code ; un wallet Manual passe Managed par sa carte, puis revient Manual ; relu à chaque fois")
    func policyBothWays() async throws {
        let service = MockUpdatesService(scenario: .accountAndCard, manualPockets: [Self.bananaPocket], delay: .zero)
        let list = UpdatesModel(session: session(), service: service)
        await list.refresh(cards: cards)
        // Le Main fait tourner une version plus ancienne : le choix vient avec la mise à jour.
        #expect(list.rows[0].policyTarget == nil)
        // Leaf suit la flotte : on lui propose de revenir à Manual.
        #expect(list.rows[2].policyTarget?.managed == false)

        let banana = try #require(list.rows.first { $0.address == Self.bananaPocket })
        #expect(banana.policyTarget == nil, "Banana runs an older version: no choice before its update")
        let update = UpdateFlowModel(row: banana, target: try #require(banana.target), session: list.session, signer: MockChipSigner(delay: .zero), service: service)
        await update.start()
        update.pinEntered("1234")
        await update.scan()
        guard case .done = update.screen else { Issue.record("expected done, got \(update.screen)"); return }
        await list.refresh(cards: cards)

        for managed in [true, false] {
            let row = try #require(list.rows.first { $0.address == Self.bananaPocket })
            let target = try #require(row.policyTarget)
            #expect(target.managed == managed)
            let flow = UpdateFlowModel(row: row, target: target, session: list.session, signer: MockChipSigner(delay: .zero), service: service)
            await flow.start()
            #expect(flow.prepared?.route == .setPolicy(managed: managed))
            #expect(flow.prepared?.call.approvers.cards.map(\.hex) == [k1])
            flow.pinEntered("1234")
            await flow.scan()
            guard case .done = flow.screen else { Issue.record("expected done, got \(flow.screen)"); return }
            await list.refresh(cards: cards)
            #expect(list.rows.first { $0.address == Self.bananaPocket }?.isManaged == managed)
        }
        #expect(service.sendCount == 3)
    }
}
