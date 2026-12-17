import Foundation
import Testing
@testable import ChimpDAO

#if CHIMP_ADMIN
/// « Prepare cards » (Chimp Admin, Meridian) : l'assistant pas à pas. Clé générée si besoin, numéro et note, argent de
/// départ, enregistrement sur testnet ; journal exportable ; reprise sans double enregistrement ; jamais de PIN.
struct PrepareCardsTests {
    /// Une clé de carte différente par numéro (même format que la vraie : 65 octets, `04…`).
    private func key(_ n: UInt8) -> ChipPublicKey {
        var bytes = Fixture.infineonKey.bytes
        bytes[bytes.count - 1] = n
        return try! ChipPublicKey(bytes)
    }

    /// La carte posée : vierge (sa clé est générée), déjà munie d'une clé, avec PIN, ou une DUOX.
    private final class FakeCard: ChipReader, ChipKeyGenerator, @unchecked Sendable {
        enum Kind { case blank, keyed, keyedWithPIN, duox }
        var kind: Kind
        var key: ChipPublicKey
        private(set) var generated = 0
        init(_ kind: Kind, key: ChipPublicKey) { self.kind = kind; self.key = key }

        func generateKeyOnEmptySlot() async throws -> ChipKeyInfo {
            switch kind {
            case .blank:
                generated += 1
                kind = .keyed
                return ChipKeyInfo(kind: .infineon2Go, publicKey: key, pinActive: false)
            case .keyed, .keyedWithPIN: throw ChipError.keyAlreadyPresent
            case .duox: throw ChipError.keyGenerationUnsupported("NXP MIFARE DUOX")
            }
        }

        /// Une seule session : génération si vierge, sinon lecture (comme `ChipKeyGeneration.readOrGenerateKey`).
        private(set) var sessions = 0
        func readOrGenerateKey() async throws -> ChipKeyInfo {
            sessions += 1
            if kind == .blank { return try await generateKeyOnEmptySlot() }
            return try await readKey()
        }

        func readKey() async throws -> ChipKeyInfo {
            switch kind {
            case .blank: throw ChipError.noKey(statusWord: 0x6A88)
            case .keyed: return ChipKeyInfo(kind: .infineon2Go, publicKey: key, pinActive: false)
            case .keyedWithPIN: return ChipKeyInfo(kind: .infineon2Go, publicKey: key, pinActive: true)
            case .duox: return ChipKeyInfo(kind: .duox, publicKey: Fixture.duoxKey, pinActive: false)
            }
        }
    }

    /// Testnet factice : se souvient des cartes enregistrées, compte les `mint`.
    private final class FakeChain: CardEnrolmentService, @unchecked Sendable {
        var enrolled: Set<ChipPublicKey> = []
        private(set) var mints = 0
        var failNextEnrol = false
        /// Simulation refusée par le contrat (ex. : « UnexpectedSize ») : rien n'est envoyé.
        var rejectNextEnrol = false
        /// Le dessin demandé au dernier `inspect` : il fait partie du digest que la carte signe.
        private(set) var lastURI: String?
        func inspect(_ card: ChipKeyInfo, uri: String?) async throws -> EnrolmentInspection {
            lastURI = uri
            let mock = MockCardEnrolmentService(alreadyEnrolled: enrolled.contains(card.publicKey), delay: .zero)
            return try await mock.inspect(card, uri: uri)
        }
        func enrol(_ plan: EnrolmentPlan, signed: ChipSignedDigest) async throws -> EnrolmentResult {
            if rejectNextEnrol {
                rejectNextEnrol = false
                throw StellarError.rpc("Simulation failed: HostError: Error(WasmVm, UnexpectedSize) (mock)")
            }
            mints += 1
            enrolled.insert(plan.card.publicKey)
            if failNextEnrol {
                failNextEnrol = false
                throw StellarError.rpc("timeout after sending (mock)")
            }
            return try await MockCardEnrolmentService(delay: .zero).enrol(plan, signed: signed)
        }
    }

    private func model(card: FakeCard, chain: FakeChain, signer: RecordingSigner = RecordingSigner(),
                       store: MemoryPreparedCardsStore = MemoryPreparedCardsStore(),
                       funder: MockTestnetFunding = MockTestnetFunding()) -> PrepareCardsModel {
        funder.delay = .zero
        return PrepareCardsModel(reader: card, generator: card, signer: signer, makeService: { chain }, store: store, funder: funder,
                                 readXLM: { _ in 50 }, now: { Date(timeIntervalSince1970: 1_792_500_000) })
    }

    /// Étapes 1 à 3 : tap, numéro (proposé) et note, montant ; s'arrête avant le tap de l'étape 4.
    private func goToFinishing(_ model: PrepareCardsModel, number: Int? = nil, note: String = "", xlm: Int? = 50) async {
        await model.startCard()
        guard case .identify(let draft) = model.step else { Issue.record("expected identify, got \(model.step)"); return }
        model.confirmIdentity(number: number ?? draft.entry.number, note: note)
        model.chooseStartingMoney(xlm)
    }

    private func finishedEntry(_ model: PrepareCardsModel) -> PreparedCard? {
        if case .ready(let entry) = model.step { return entry }
        Issue.record("expected ready, got \(model.step)")
        return nil
    }

    @Test("Carte vierge : clé créée au tap 1, numéro proposé #001, note, 50 XLM ; la carte signe sans PIN ; journal complet")
    func blankCard() async throws {
        let card = FakeCard(.blank, key: key(1))
        let chain = FakeChain()
        let signer = RecordingSigner()
        let store = MemoryPreparedCardsStore()
        let funder = MockTestnetFunding()
        let model = model(card: card, chain: chain, signer: signer, store: store, funder: funder)
        await model.startCard()
        guard case .identify(let draft) = model.step else { Issue.record("expected identify, got \(model.step)"); return }
        #expect(draft.entry.number == 1 && card.generated == 1)
        model.confirmIdentity(number: 1, note: "  Demo card  ")
        guard case .startingMoney = model.step else { Issue.record("expected startingMoney"); return }
        model.chooseStartingMoney(50)
        guard case .finishing(_, .waitingForTap) = model.step else { Issue.record("expected finishing"); return }
        #expect(model.cards.isEmpty, "Rien n'est écrit avant le tap 2")
        await model.signAndRegister()
        let done = try #require(finishedEntry(model))
        #expect(done.numberText == "#001" && done.note == "Demo card")
        #expect(done.status == .prepared && done.transactionHash != nil && done.wallet.hasPrefix("C"))
        #expect(done.isFunded && done.fundingText == "50 XLM" && funder.funded == [done.wallet])
        #expect(signer.calls.count == 1 && signer.calls[0].pin == nil, "Jamais de PIN")
        #expect(signer.newPINs.isEmpty, "Jamais de SET PIN")
        #expect(chain.mints == 1)
        #expect(store.cards == model.cards && model.cards.count == 1)
        #expect(model.nextNumber == 2 && model.readyCount == 1)
    }

    @Test("Argent de départ : de 1 à 1000 XLM, sinon on reste à l'étape 3 ; « None » n'envoie rien ; un autre montant est envoyé tel quel et proposé à la carte suivante")
    func startingMoney() async throws {
        let bounds = model(card: FakeCard(.blank, key: key(22)), chain: FakeChain())
        await bounds.startCard()
        guard case .identify(let draft) = bounds.step else { Issue.record("expected identify"); return }
        bounds.confirmIdentity(number: draft.entry.number, note: "")
        #expect(bounds.amountProblem(0) != nil && bounds.amountProblem(1001) != nil && bounds.amountProblem(nil) != nil)
        #expect(bounds.amountProblem(1) == nil && bounds.amountProblem(1000) == nil)
        bounds.chooseStartingMoney(1001)
        guard case .startingMoney = bounds.step else { Issue.record("expected startingMoney, got \(bounds.step)"); return }

        let chain = FakeChain()
        let store = MemoryPreparedCardsStore()
        let funder = MockTestnetFunding()
        let first = model(card: FakeCard(.blank, key: key(20)), chain: chain, store: store, funder: funder)
        await goToFinishing(first, xlm: nil)
        await first.signAndRegister()
        let none = try #require(finishedEntry(first))
        #expect(none.funding == .declined && none.fundingText == "none" && !none.needsFunding)
        #expect(funder.funded.isEmpty)
        #expect(first.lastStartingXLM == nil)

        let second = model(card: FakeCard(.blank, key: key(21)), chain: chain, store: store, funder: funder)
        await goToFinishing(second, xlm: 120)
        await second.signAndRegister()
        let custom = try #require(finishedEntry(second))
        #expect(custom.fundingText == "120 XLM" && custom.startingXLM == 120)
        #expect(second.lastStartingXLM == 120, "Proposé à la carte suivante")
    }

    @Test("Tap 2 qui échoue : argent raté (renvoyé sans tap), réponse perdue (relue sur la chaîne, pas de second mint), signature refusée, session fermée ; chaque échec laisse la carte reprenable")
    func step4Failures() async throws {
        // Argent raté : la carte reste enregistrée ; « Send the test money again » ne renvoie que l'argent, sans tap.
        let chain = FakeChain()
        let signer = RecordingSigner()
        let funder = MockTestnetFunding()
        let money = model(card: FakeCard(.blank, key: key(11)), chain: chain, signer: signer, funder: funder)
        await goToFinishing(money)
        guard case .finishing(let draft, _) = money.step else { Issue.record("expected finishing"); return }
        funder.failing = [draft.entry.wallet]
        await money.signAndRegister()
        guard case .finishing(let failed, .moneyFailed) = money.step else { Issue.record("expected moneyFailed, got \(money.step)"); return }
        #expect(failed.entry.status == .prepared && !failed.entry.isFunded)
        #expect(money.cards.first?.status == .prepared, "Notée enregistrée au journal")
        funder.failing = []
        await money.retryMoney()
        let moneyDone = try #require(finishedEntry(money))
        #expect(moneyDone.isFunded && chain.mints == 1 && signer.calls.count == 1)

        // Enregistrement raté (réponse perdue) : « Tap the card again » relit la chaîne, pas de second mint, puis l'argent.
        let lostChain = FakeChain()
        lostChain.failNextEnrol = true
        let lostSigner = RecordingSigner()
        let lost = model(card: FakeCard(.blank, key: key(12)), chain: lostChain, signer: lostSigner)
        await goToFinishing(lost)
        await lost.signAndRegister()
        guard case .finishing(_, .registerFailed) = lost.step else { Issue.record("expected registerFailed, got \(lost.step)"); return }
        #expect(lostChain.mints == 1, "Le mint est parti, mais l'app n'a pas eu la réponse")
        await lost.retryRegistration()
        let recovered = try #require(finishedEntry(lost))
        #expect(recovered.status == .alreadyReady && recovered.isFunded)
        #expect(lostChain.mints == 1 && lostSigner.calls.count == 1, "Ni second mint ni second tap")

        // Signature refusée par la carte (rien d'envoyé) : « Tap the card again » relit la chaîne, puis la carte resigne.
        let refusedChain = FakeChain()
        let refusedSigner = RecordingSigner()
        refusedSigner.failNext = ChipError.transport("tag lost")
        let refused = model(card: FakeCard(.blank, key: key(13)), chain: refusedChain, signer: refusedSigner)
        await goToFinishing(refused)
        await refused.signAndRegister()
        guard case .finishing(_, .registerFailed) = refused.step else { Issue.record("expected registerFailed, got \(refused.step)"); return }
        #expect(refusedChain.mints == 0 && refused.cards.isEmpty, "Rien n'est parti, rien n'est noté")
        await refused.retryRegistration()
        let resigned = try #require(finishedEntry(refused))
        #expect(resigned.status == .prepared && refusedChain.mints == 1)

        // Session NFC fermée au tap 2 : retour à « Tap the card », rien n'est écrit.
        let cancelSigner = RecordingSigner()
        cancelSigner.failNext = ChipError.cancelled
        let cancelled = model(card: FakeCard(.blank, key: key(14)), chain: FakeChain(), signer: cancelSigner)
        await goToFinishing(cancelled)
        await cancelled.signAndRegister()
        guard case .finishing(_, .waitingForTap) = cancelled.step else { Issue.record("expected waitingForTap, got \(cancelled.step)"); return }
        #expect(cancelled.cards.isEmpty)
    }

    @Test("Carte déjà connue : dans le journal (sa fiche, l'argent manquant part une seule fois), enregistrée ailleurs (étape 2 puis sa fiche), reprise après une coupure (relue sur la chaîne, jamais deux mints) ; rien n'est signé")
    func alreadyKnownCards() async throws {
        // Dans le journal : sa fiche, rien de signé ; l'argent manquant part depuis la fiche.
        let chain = FakeChain()
        let signer = RecordingSigner()
        let funder = MockTestnetFunding()
        let model = model(card: FakeCard(.blank, key: key(3)), chain: chain, signer: signer, funder: funder)
        await goToFinishing(model)
        guard case .finishing(let draft, _) = model.step else { Issue.record("expected finishing"); return }
        funder.failing = [draft.entry.wallet]
        await model.signAndRegister()
        funder.failing = []
        await model.startCard()
        guard case .alreadyReady(let sheet) = model.step else { Issue.record("expected alreadyReady, got \(model.step)"); return }
        #expect(sheet.numberText == "#001" && sheet.needsFunding)
        await model.sendMoneyFromSheet()
        guard case .alreadyReady(let funded) = model.step else { Issue.record("expected alreadyReady"); return }
        #expect(funded.isFunded && funder.funded.count == 1)
        await model.sendMoneyFromSheet()
        #expect(funder.funded.count == 1, "Jamais deux fois")
        #expect(chain.mints == 1 && signer.calls.count == 1)
        await model.loadBalance(of: funded.wallet)
        #expect(model.balances[funded.wallet] == .xlm(50))

        // Enregistrée ailleurs : étape 2 pour son numéro, puis sa fiche ; rien n'est signé.
        let elsewhere = FakeChain()
        elsewhere.enrolled = [key(2)]
        let elsewhereSigner = RecordingSigner()
        let terminal = self.model(card: FakeCard(.keyed, key: key(2)), chain: elsewhere, signer: elsewhereSigner)
        await terminal.startCard()
        guard case .identify(let terminalDraft) = terminal.step else { Issue.record("expected identify, got \(terminal.step)"); return }
        #expect(terminalDraft.plan == nil)
        terminal.confirmIdentity(number: 7, note: "From the terminal")
        guard case .alreadyReady(let entry) = terminal.step else { Issue.record("expected alreadyReady"); return }
        #expect(entry.status == .alreadyReady && entry.number == 7 && entry.note == "From the terminal")
        #expect(elsewhereSigner.calls.isEmpty && elsewhere.mints == 0 && terminal.cards.count == 1)

        // Coupure pendant l'envoi puis app rouverte : relue sur la chaîne, même numéro et même note, jamais deux mints.
        let card = FakeCard(.blank, key: key(4))
        let cutChain = FakeChain()
        cutChain.failNextEnrol = true
        let store = MemoryPreparedCardsStore()
        let first = self.model(card: card, chain: cutChain, store: store)
        await goToFinishing(first, note: "Booth")
        await first.signAndRegister()
        let cut = try #require(store.cards.first)
        #expect(cut.number == 1 && !cut.isDone)
        let reopened = self.model(card: card, chain: cutChain, store: store)
        #expect(reopened.nextNumber == 2)
        await reopened.startCard()
        guard case .alreadyReady(let done) = reopened.step else { Issue.record("expected alreadyReady, got \(reopened.step)"); return }
        #expect(done.number == 1 && done.note == "Booth" && done.status == .alreadyReady && done.needsFunding)
        #expect(cutChain.mints == 1, "Aucun second enregistrement")
    }

    @Test("Enregistrement raté puis app rouverte : la carte retapée reprend à l'étape 2 (numéro et note gardés), puis s'enregistre une fois")
    func resumeAfterFailedRegistration() async throws {
        let card = FakeCard(.blank, key: key(40))
        let chain = FakeChain()
        let signer = RecordingSigner()
        let store = MemoryPreparedCardsStore()
        let first = model(card: card, chain: chain, signer: signer, store: store)
        await goToFinishing(first, note: "Apple Demo")
        chain.rejectNextEnrol = true
        await first.signAndRegister()
        #expect(chain.mints == 0 && !(store.cards.first?.isDone ?? true))

        let reopened = model(card: card, chain: chain, signer: signer, store: store)
        #expect(PreparedCardsListView.status(try #require(reopened.cards.first)).hasPrefix("Not registered yet"))
        await reopened.startCard()
        guard case .identify(let draft) = reopened.step else { Issue.record("expected identify, got \(reopened.step)"); return }
        #expect(draft.entry.number == 1 && draft.entry.note == "Apple Demo" && card.generated == 1)
        #expect(card.sessions == 2, "Une seule session NFC par tap 1, même pour une carte qui a déjà sa clé")
        reopened.confirmIdentity(number: 1, note: "Apple Demo")
        reopened.chooseStartingMoney(50)
        await reopened.signAndRegister()
        guard case .ready(let done) = reopened.step else { Issue.record("expected ready, got \(reopened.step)"); return }
        #expect(done.status == .prepared && chain.mints == 1 && reopened.cards.count == 1)
        #expect(PreparedCardsListView.status(done) == "Ready · 50 XLM sent")
    }

    @Test("Carte à refuser : avec un PIN, ou une DUOX (Infineon seulement) : « can't be prepared », rien n'est signé ni noté")
    func refusedCards() async {
        for (kind, reason) in [(FakeCard.Kind.keyedWithPIN, "PIN"), (.duox, "Infineon")] {
            let signer = RecordingSigner()
            let chain = FakeChain()
            let model = model(card: FakeCard(kind, key: key(5)), chain: chain, signer: signer)
            await model.startCard()
            guard case .cannotPrepare(let message) = model.step else { Issue.record("expected cannotPrepare, got \(model.step)"); return }
            #expect(message.contains(reason))
            #expect(signer.calls.isEmpty && chain.mints == 0 && model.cards.isEmpty)
        }
    }

    @Test("Numéro déjà pris par une autre carte : refusé à l'étape 2 avec le numéro, rien n'est écrit")
    func numberTaken() async {
        let chain = FakeChain()
        let store = MemoryPreparedCardsStore()
        let first = model(card: FakeCard(.blank, key: key(7)), chain: chain, store: store)
        await goToFinishing(first)
        await first.signAndRegister()
        let second = model(card: FakeCard(.blank, key: key(8)), chain: chain, store: store)
        await second.startCard()
        guard case .identify(let draft) = second.step else { Issue.record("expected identify"); return }
        #expect(draft.entry.number == 2, "Le suivant est proposé")
        #expect(second.numberProblem(1, for: draft)?.contains("#001") == true)
        #expect(second.numberProblem(0, for: draft) != nil && second.numberProblem(nil, for: draft) != nil)
        second.confirmIdentity(number: 1, note: "")
        guard case .identify = second.step else { Issue.record("expected identify, got \(second.step)"); return }
        #expect(chain.mints == 1 && store.cards.count == 1)
    }

    @Test("CSV : colonne note, une ligne par carte dans l'ordre des numéros, champs avec virgule entre guillemets")
    func csv() async {
        let model = model(card: FakeCard(.blank, key: key(9)), chain: FakeChain())
        await goToFinishing(model, note: "Demo, booth")
        await model.signAndRegister()
        let lines = model.csv.split(separator: "\n").map(String.init)
        #expect(lines.first == "number,note,public_key,wallet_address,transaction_hash,status,test_money,test_money_hash,date")
        #expect(lines.count == 2)
        #expect(lines[1].hasPrefix("#001,\"Demo, booth\",04"))
        #expect(lines[1].contains(",prepared,50 XLM,"))
        #expect(PrepareCardsModel.csvField("failed: a, b") == "\"failed: a, b\"")
    }

    @Test("Check a card : carte prête de la liste → numéro, note, solde, « Send test money » 50 XLM noté, rien d'écrit sur la carte ; vierge, pas préparée, avec PIN, DUOX : pas d'argent possible")
    func checkACard() async throws {
        let card = FakeCard(.blank, key: key(30))
        let chain = FakeChain()
        let funder = MockTestnetFunding()
        let ready = model(card: card, chain: chain, funder: funder)
        await goToFinishing(ready, note: "Demo", xlm: nil)
        await ready.signAndRegister()
        await ready.checkCard()
        guard case .result(let result) = ready.check else { Issue.record("expected result, got \(ready.check)"); return }
        #expect(result.readiness == .ready && result.entry?.numberText == "#001" && result.entry?.note == "Demo")
        #expect(result.canReceiveMoney)
        #expect(ready.balances[result.wallet ?? ""] == .xlm(50))
        await ready.sendTestMoneyToCheckedCard()
        guard case .result(let after) = ready.check else { Issue.record("expected result"); return }
        #expect(after.sent == .sent(xlm: 50) && funder.funded == [result.wallet!])
        #expect(ready.cards.first?.isFunded == true && ready.cards.first?.fundingText == "50 XLM")
        #expect(card.generated == 1 && chain.mints == 1, "Check ne crée ni clé ni enregistrement")

        let blank = FakeCard(.blank, key: key(31))
        let blankModel = model(card: blank, chain: FakeChain())
        await blankModel.checkCard()
        #expect(blankModel.check == .result(.init(readiness: .blank, entry: nil, wallet: nil)))
        #expect(blank.generated == 0, "Check ne crée jamais de clé")

        let keyed = model(card: FakeCard(.keyed, key: key(32)), chain: FakeChain())
        await keyed.checkCard()
        guard case .result(let notPrepared) = keyed.check else { Issue.record("expected result"); return }
        #expect(notPrepared.readiness == .notPrepared && !notPrepared.canReceiveMoney)

        let withPIN = model(card: FakeCard(.keyedWithPIN, key: key(33)), chain: FakeChain())
        await withPIN.checkCard()
        guard case .result(let pin) = withPIN.check else { Issue.record("expected result"); return }
        #expect(pin.readiness == .hasPIN)

        let duox = model(card: FakeCard(.duox, key: key(34)), chain: FakeChain())
        await duox.checkCard()
        guard case .result(let other) = duox.check else { Issue.record("expected result"); return }
        #expect(other.readiness == .otherChip(ChipKind.duox.displayName))
        #expect(CheckCardView.verdict(.hasPIN).contains("PIN"))
    }

    @Test("Ancien journal (sans note ni montant) : relu, 50 XLM par défaut")
    func oldJournal() throws {
        let json = #"[{"number":3,"publicKey":"04ab","wallet":"CABC","status":{"prepared":{}},"date":0,"funding":{"funded":{"hash":"aa"}}}]"#
        let cards = try JSONDecoder().decode([PreparedCard].self, from: Data(json.utf8))
        #expect(cards.first?.note == nil && cards.first?.fundingText == "50 XLM")
    }
}
#endif
