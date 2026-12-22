import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Onboarding, étape 4 : le vrai onboarding. SET PIN et PUK (APDU comparés à `infineon2go.js`), création avec
/// reprise, enregistrement sur le téléphone seulement après confirmation sur la chaîne, et la répétition à blanc
/// (Admin) qui n'envoie ni ne crée rien.
struct RealOnboardingTests {
    private let k1Key = Fixture.infineonKey
    private let pocket = "CALWOI2Z6NZ5ULEYRXZZTN7M35CMWMS6YJXTQTVPIOQXKEKWKTVELEMX"
    private let digestA = Data(repeating: 0xA1, count: 32)
    private let digestB = Data(repeating: 0xB2, count: 32)
    private static let brokenPossession = StellarError.simulationFailed("Error(Auth, InvalidAction)")

    // MARK: SET PIN (Core)

    @Test("SET PIN : 00 40 00 00 <Lc> <PIN> 08, comme setPin() du bridge ; PIN de 4 à 62 octets")
    func setPINAPDU() throws {
        #expect(try Infineon2Go.setPINAPDU(pin: "1234").hexString == "00400000043132333408")
        #expect(throws: ChipError.invalidPINLength) { try Infineon2Go.setPINAPDU(pin: "123") }
    }

    @Test("Réponse à SET PIN : PUK = 8 premiers octets ; erreurs comme pinError")
    func setPINResponse() throws {
        #expect(try Infineon2Go.parseSetPIN(APDUResponse(data: FakeInfineon.issuedPUK, sw1: 0x90, sw2: 0x00)) == FakeInfineon.issuedPUK)
        #expect(throws: ChipError.malformedResponse("SET PIN returned 4 bytes, expected a 8-byte PUK")) {
            try Infineon2Go.parseSetPIN(APDUResponse(data: Data(count: 4), sw1: 0x90, sw2: 0x00))
        }
        #expect(throws: ChipError.status(command: "SET PIN", statusWord: 0x6985)) {
            try Infineon2Go.parseSetPIN(APDUResponse(data: Data(), sw1: 0x69, sw2: 0x85))
        }
    }

    @Test("Un tap : SET PIN puis, pour chaque digest, SELECT → VERIFY PIN → SIGN, le PUK est rendu ; l'essai suivant ne redéfinit jamais le PIN")
    func setPINAndSignStory() async throws {
        let card = FakeInfineon(key: k1Key, pin: nil)
        let result = try await ChipSigning.setPINAndSign(card, digests: [digestA, digestB], expectedKey: k1Key, newPIN: "1234")
        #expect(result.puk == FakeInfineon.issuedPUK)
        #expect(result.signatures.count == 2)
        // Détection (SELECT), lecture (SELECT, GET KEY INFO), SET PIN, puis deux signatures.
        #expect(card.sent.map { $0.prefix(2).hexString } == ["00a4", "00a4", "0016", "00a4", "0040", "00a4", "0044", "0018", "00a4", "0044", "0018"])

        // La carte a maintenant son PIN (essai précédent, PUK perdu) : il est vérifié, jamais redéfini, et aucun PUK n'est rendu.
        let sentBefore = card.sent.count
        let again = try await ChipSigning.setPINAndSign(card, digests: [digestA, digestB], expectedKey: k1Key, newPIN: "1234")
        #expect(again.puk == nil)
        #expect(!card.sent.dropFirst(sentBefore).contains { $0.prefix(2).hexString == "0040" })
        #expect(card.sent.filter { $0.prefix(2).hexString == "0040" }.count == 1)
        await #expect(throws: ChipError.pinAlreadySet) { try await Infineon2Go.setPIN(card, pin: "9999") }
    }

    @Test("PIN défini mais signature ratée (carte retirée) : l'erreur porte le PUK, il n'est jamais perdu")
    func pukNeverLost() async throws {
        let card = FakeInfineon(key: k1Key, pin: nil, drop: .sign(after: 1))
        do {
            _ = try await ChipSigning.setPINAndSign(card, digests: [digestA, digestB], expectedKey: k1Key, newPIN: "1234")
            Issue.record("expected a failure")
        } catch let error as PINSetButSigningFailed {
            #expect(error.puk == FakeInfineon.issuedPUK)
            #expect(error.underlying == .transport("Tag connection lost"))
        }
    }

    // MARK: Création et reprise

    @Test("Reprise de la création : ce qui est déjà fait sur la chaîne se saute et la possession n'est exigée que s'il reste un envoi à payer ; rien n'est confirmé sans que la chaîne le montre")
    func creationResumesFromTheChain() async throws {
        let plan = try plan()
        let steps: [CreationStep] = [.checkingCard, .creatingAccount, .linkingCard, .confirming]
        struct Row {
            let name: String
            var deployed = false
            var linked = false
            var brokenPossession = false
            var ledger: UInt32 = 900
            /// Les appels qui coûtent, dans l'ordre.
            let calls: [String]
            var deploys = false
            var links = false
        }
        let rows = [
            // Le cas du mainnet (2026-12-11) : un compte fini restait inaccessible parce que la possession échouait.
            Row(name: "tout est fait, possession qui échouerait", deployed: true, linked: true, brokenPossession: true, calls: []),
            Row(name: "tout est fait", deployed: true, linked: true, calls: []),
            Row(name: "tout est fait, signature set_owner expirée", deployed: true, linked: true, ledger: 10_000, calls: []),
            Row(name: "rien de fait : la possession d'abord, avant tout ce qui coûte", calls: ["possession", "deploy", "link"], deploys: true, links: true),
            Row(name: "déployé, pas relié", deployed: true, calls: ["possession", "link"], links: true),
            Row(name: "relié, pas déployé", linked: true, calls: ["possession", "deploy"], deploys: true),
        ]
        for row in rows {
            let chain = FakeAccountChain(deployed: row.deployed, linked: row.linked)
            chain.ledger = row.ledger
            if row.brokenPossession { chain.possessionError = Self.brokenPossession }
            var reported: [CreationStep] = []
            let result = try await AccountCreator(chain: chain).create(plan, signatures: signatures()) { reported.append($0) }
            #expect(reported == steps, "\(row.name) : les quatre étapes sont rapportées dans l'ordre")
            #expect(chain.calls == row.calls, "\(row.name)")
            #expect((result.deploymentHash != nil) == row.deploys, "\(row.name) : déploiement")
            #expect((result.linkHash != nil) == row.links, "\(row.name) : lien")
            let again = try await AccountCreator(chain: chain).create(plan, signatures: signatures()) { _ in }
            #expect(chain.calls == row.calls, "\(row.name) : le compte fini, on ne fait que relire")
            #expect(again.deploymentHash == nil && again.linkHash == nil, "\(row.name)")
        }

        let broken = FakeAccountChain()
        broken.possessionError = Self.brokenPossession
        await #expect(throws: Self.brokenPossession) { _ = try await AccountCreator(chain: broken).create(plan, signatures: signatures()) { _ in } }
        #expect(broken.calls == ["possession"], "Un envoi reste à faire et la possession échoue : ni déploiement ni lien")

        // Sauter la possession n'ouvre pas le compte d'un autre : la confirmation exige que le compte liste cette carte.
        let unlisted = FakeAccountChain(deployed: true, linked: true)
        unlisted.hasTheCard = false
        unlisted.possessionError = Self.brokenPossession
        await #expect(throws: AccountCreationError.notConfirmedOnChain("the account doesn't list the card yet")) {
            _ = try await AccountCreator(chain: unlisted).create(plan, signatures: signatures()) { _ in }
        }

        // Une naissance par passkey a déjà pris ce sel : rien n'est envoyé.
        let taken = FakeAccountChain(deployed: true)
        taken.hasTheCard = false
        await #expect(throws: AccountCreationError.addressTaken(plan.account)) {
            _ = try await AccountCreator(chain: taken).create(plan, signatures: signatures()) { _ in }
        }
        #expect(!taken.calls.contains("link"))

        let neverLands = FakeAccountChain()
        neverLands.linkLandsOnChain = false
        await #expect(throws: AccountCreationError.notConfirmedOnChain("the card doesn't point to the account yet")) {
            _ = try await AccountCreator(chain: neverLands).create(plan, signatures: signatures()) { _ in }
        }

        // Un envoi reste à faire et la signature a expiré (moins de 20 ledgers) : rien n'est envoyé, un nouveau tap est demandé.
        let expired = FakeAccountChain(deployed: true)
        expired.ledger = 10_000
        await #expect(throws: AccountCreationError.signatureExpired) {
            _ = try await AccountCreator(chain: expired).create(plan, signatures: signatures()) { _ in }
        }
        #expect(!expired.calls.contains("link"))
    }

    @Test("Classement des erreurs : réseau, compte de frais, non confirmé, signature expirée ou refusée")
    func problemKinds() {
        #expect(CreationProblem.from(StellarError.rpc("x")).kind == .network)
        #expect(CreationProblem.from(FeeAccountError.notFunded("GCCEZQBG5KTHWXPU3FJWHWISNIUHENXKXZKY4QMVA4BL3ZRLGIBPLRFY")).kind == .feeAccount)
        #expect(CreationProblem.from(FeeAccountError.aboveCap(fee: 40_000_000, cap: 30_000_000)).kind == .feeAccount)
        #expect(CreationProblem.from(StellarError.notConfirmed(hash: "h")).kind == .notConfirmed)
        #expect(CreationProblem.from(AccountCreationError.signatureExpired).needsNewTap)
        #expect(CreationProblem.from(StellarError.signatureRejected("x")).needsNewTap)
        #expect(!CreationProblem.from(StellarError.rpc("x")).needsNewTap)
    }

    // MARK: Parcours réel (ViewModel)

    @Test("Vrai tap d'une Infineon sans PIN : lectures réseau d'abord, puis un seul tap (possession et set_owner) avec SET PIN, PUK gardé pour l'écran, PIN effacé")
    func realTapSetsPIN() async throws {
        let signer = RecordingSigner()
        let service = MockAccountSetupService(delay: .zero)
        let model = ceremony(signer: signer, service: service)
        await model.pinEnter("1234", "1234")
        model.openTapSheet(.real)
        #expect(await model.scan() == .signed)
        #expect(service.prepareCount == 1)
        let plan = try #require(service.lastPlan)
        #expect(signer.calls.count == 1)
        #expect(signer.calls[0].digests == [plan.challenge, plan.setOwner.digest])
        #expect(signer.calls[0].expectedKey == k1Key)
        #expect(signer.newPINs == ["1234"])
        #expect(model.unlockCode == signer.puk)
        #expect(model.pinWasSet)
        #expect(model.pinMode == .existing)
        #expect(!model.isShowingTapSheet)
        model.acknowledgeUnlockCode()
        #expect(model.unlockCode == nil)
    }

    @Test("Création réussie : le compte n'est enregistré qu'après confirmation, avec prénom, nom et couleur")
    func savedOnlyAfterConfirmation() async throws {
        let store = InMemoryLocalWalletStore()
        let session = AppSession(store: store, config: .testnet)
        let model = ceremony(signer: RecordingSigner(), session: session)
        model.firstName = "Barth"
        model.cardName = "Jungle"
        model.cardColor = .leaf
        model.usesCardDesign = true
        await model.pinEnter("1234", "1234")
        model.openTapSheet(.real)
        #expect(await model.scan() == .signed)
        #expect(store.saveCount == 0, "Rien n'est enregistré avant la création")
        await model.create()
        let account = try #require(model.createdResult?.account)
        #expect(store.wallet.account?.address == account)
        #expect(store.wallet.firstName == "Barth")
        #expect(store.wallet.account?.cards.first?.name == "Jungle")
        #expect(store.wallet.account?.cards.first?.color == "leaf")
        #expect(store.wallet.account?.cards.first?.usesDesign == true, "Le dessin choisi en A5 est gardé avec la couleur")
        #expect(store.wallet.hint(for: k1Key) == account)
        #expect(session.showsOnboarding)
        session.finishOnboarding()
        #expect(!session.showsOnboarding)
    }

    @Test("Échec de la création : rien n'est enregistré ; « Try again » reprend avec les mêmes signatures, sans nouveau tap")
    func failureThenRetry() async throws {
        let store = InMemoryLocalWalletStore()
        let session = AppSession(store: store, config: .testnet)
        let chain = FakeAccountChain()
        chain.linkError = FeeAccountError.notFunded("GCCEZQBG5KTHWXPU3FJWHWISNIUHENXKXZKY4QMVA4BL3ZRLGIBPLRFY")
        let signer = RecordingSigner()
        let model = ceremony(signer: signer, session: session, chain: chain)
        await model.pinEnter("1234", "1234")
        model.openTapSheet(.real)
        #expect(await model.scan() == .signed)
        await model.create()
        guard case .failed(let problem) = model.phase else { Issue.record("expected a failure"); return }
        #expect(problem.kind == .feeAccount)
        #expect(store.saveCount == 0)
        #expect(model.lastReachedStep == .linkingCard)
        chain.linkError = nil
        await model.create()
        #expect(model.createdResult != nil)
        #expect(signer.newPINs.count == 1)
        #expect(chain.calls.filter { $0 == "deploy" }.count == 1, "Le compte déjà déployé n'est pas redéployé")
    }

    @Test("Signature expirée : nouveau tap avec le PIN ressaisi, vérifié (VERIFY), jamais redéfini")
    func expiredSignatureNewTap() async throws {
        let chain = FakeAccountChain()
        // Le plan factice signe jusqu'au ledger 1120 : à 1110, il reste moins de 20 ledgers.
        chain.ledger = 1_110
        let signer = RecordingSigner()
        let model = ceremony(signer: signer, chain: chain)
        await model.pinEnter("1234", "1234")
        model.openTapSheet(.real)
        #expect(await model.scan() == .signed)
        await model.create()
        guard case .failed(let problem) = model.phase else { Issue.record("expected a failure"); return }
        #expect(problem.needsNewTap)
        model.prepareNewTap()
        #expect(model.pinMode == .existing)
        #expect(model.pinStep == .first)
        model.pinCompleted("1234")
        chain.ledger = 900
        model.openTapSheet(.real)
        #expect(await model.scan() == .signed)
        #expect(signer.newPINs == ["1234"])
        #expect(signer.calls.last?.pin == "1234")
    }

    @Test("PIN défini mais signature ratée : PUK montré, puis nouveau tap avec le même PIN (gardé en mémoire), sans SET PIN")
    func pinSetButSigningFailed() async throws {
        let signer = RecordingSigner()
        signer.setPINError = PINSetButSigningFailed(puk: Data([0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44]), underlying: .transport("lost"))
        let model = ceremony(signer: signer)
        await model.pinEnter("1234", "1234")
        model.openTapSheet(.real)
        #expect(await model.scan() == .pinSetOnly)
        #expect(model.unlockCode?.hexString == "aabbccdd11223344")
        #expect(model.pinMode == .existing)
        #expect(model.tapProblem?.kind == .cardMoved)
        model.acknowledgeUnlockCode()
        #expect(model.canFinish)
        model.openTapSheet(.real)
        #expect(await model.scan() == .signed)
        #expect(signer.newPINs.count == 1)
        #expect(signer.calls.last?.pin == "1234")
    }

    @Test("Une carte avec PIN demande le sien (vérifié, jamais redéfini) ; une DUOX n'en a pas : ni PIN ni SET PIN, un tap")
    func existingPINAndDuox() async throws {
        let withPIN = RecordingSigner()
        let existing = ceremony(choice(pinActive: true), signer: withPIN)
        existing.pinCompleted("5678")
        #expect(await existing.scan() == .signed)
        #expect(withPIN.newPINs.isEmpty)
        #expect(withPIN.calls.first?.pin == "5678")
        #expect(existing.unlockCode == nil)

        let signer = RecordingSigner()
        let duox = ceremony(choice(.duox), signer: signer)
        duox.openTapSheet(.real)
        #expect(await duox.scan() == .signed)
        #expect(signer.newPINs.isEmpty)
        #expect(signer.calls.first?.pin == nil)
        #expect(duox.unlockCode == nil)
    }

    @Test("Un tap qui échoue est dit à l'écran, jamais avalé : annulé (retour à l'attente, sans message), mauvaise carte, mauvais PIN, PIN bloqué, carte bougée, réseau en panne avant le tap")
    func tapFailures() async throws {
        func failedTap(_ error: ChipError, pinActive: Bool = false) async throws -> AccountSetupModel {
            let model = ceremony(choice(pinActive: pinActive), signer: RecordingSigner(error: error))
            if pinActive { model.pinCompleted("0000") } else { await model.pinEnter("1234", "1234") }
            #expect(await model.scan() != .signed)
            return model
        }

        let cancelled = try await failedTap(.cancelled)
        #expect(cancelled.phase == .editing)
        #expect(cancelled.isShowingTapSheet)
        #expect(cancelled.tapProblem == nil)

        #expect(try await failedTap(.wrongCard).tapProblem?.kind == .wrongCard)

        let wrongPIN = try await failedTap(.wrongPIN(retriesLeft: 2), pinActive: true)
        #expect(wrongPIN.pinState == .wrong(triesLeft: 2))
        #expect(wrongPIN.pinStep == .first, "Le PIN refusé est effacé : l'utilisateur le retape")

        #expect(try await failedTap(.pinLocked, pinActive: true).pinState == .blocked)

        let moved = try await failedTap(.transport("Tag connection lost"))
        #expect(moved.tapProblem?.kind == .cardMoved)
        #expect(moved.tapProblem?.technicalDetails.contains("Tag connection lost") == true)

        let signer = RecordingSigner()
        let offline = ceremony(signer: signer, service: FailingPrepareService())
        await offline.pinEnter("1234", "1234")
        #expect(await offline.scan() != .signed)
        #expect(signer.calls.isEmpty, "La carte n'est jamais sollicitée")
        #expect(offline.tapProblem?.kind == .couldntCheck)
    }

    @Test("« Create my account » refusé avant le PIN : une app plus ancienne que la chaîne, une passkey sans compte de frais ou une feuille fermée se disent avec leurs mots, pas comme une panne ; le réseau reste le réseau, et le PIN ne s'ouvre pas")
    func refusedBeforeThePIN() async throws {
        let refusals: [any Error] = [PasskeyBirthError.wasmNotRecognised("6907d84f"), FeeAccountError.noPRF, PasskeyError(fault: .cancelled, reason: "x")]
        for error in refusals + [URLError(.notConnectedToInternet)] {
            let onboarding = makeOnboardingModel(makeSetup: { self.ceremony($0, signer: RecordingSigner(), feeSetup: { _ in throw error }) })
            onboarding.startNewAccount(with: choice())
            onboarding.path = [.confirmCreate]
            onboarding.confirmCreate(.real)
            let setup = try #require(onboarding.setup)
            await setup.feeWait?.value
            #expect(setup.tapProblem?.kind == (error is URLError ? .couldntCheck : .passkey(PasskeyOnboardingModel.wording(error))))
            #expect(onboarding.path == [.confirmCreate] && setup.needsFees, "On peut réessayer d'ici")
        }
    }

    @Test("Saisies de la cérémonie : prénom et nom de carte bornés ; PIN à choisir, à saisir ou absent selon la carte, 4 chiffres seulement, deux saisies différentes = on recommence")
    func ceremonyInputs() throws {
        let model = ceremony(signer: RecordingSigner())
        model.firstName = "   "
        #expect(!model.canContinueFromName)
        model.firstName = " Léo "
        #expect(model.canContinueFromName)
        #expect(model.trimmedFirstName == "Léo")
        model.firstName = String(repeating: "a", count: 31)
        #expect(!model.canContinueFromName)
        #expect(!model.canContinueFromCard)
        model.cardName = "Jungle"
        #expect(model.canContinueFromCard)
        model.cardName = String(repeating: "b", count: 21)
        #expect(!model.canContinueFromCard)
        #expect(model.cardNumber == "0007")

        #expect(model.pinMode == .choose)
        #expect(!model.canFinish)
        #expect(ceremony(choice(pinActive: true), signer: RecordingSigner()).pinMode == .existing)
        let duox = ceremony(choice(.duox), signer: RecordingSigner())
        #expect(duox.pinMode == .none)
        #expect(duox.canFinish)

        model.pinCompleted("12a4")
        model.pinCompleted("123")
        #expect(model.pinStep == .first)
        model.pinCompleted("1234")
        #expect(model.pinStep == .confirm)
        #expect(model.pinEntry.isEmpty)
        model.pinCompleted("4321")
        #expect(model.pinState == .mismatch)
        #expect(model.pinStep == .first)
        #expect(!model.canFinish)
        model.pinCompleted("1234")
        model.pinCompleted("1234")
        #expect(model.pinStep == .done)
        #expect(model.canFinish)
        model.restartPIN()
        #expect(model.pinStep == .first)
        #expect(!model.canFinish)
    }

    #if CHIMP_ADMIN
    @Test("Répétition à blanc, de A3 à A7 : un seul tap lancé tout seul, SET PIN jamais envoyé, ni création ni enregistrement, retour à A1")
    func rehearsalSendsAndSavesNothing() async throws {
        let store = InMemoryLocalWalletStore()
        let session = AppSession(store: store, config: .testnet)
        let service = MockAccountSetupService(scenario: .networkError, delay: .zero)
        let chain = FakeAccountChain()
        let card = FakeInfineon(key: k1Key, pin: nil)
        let onboarding = makeOnboardingModel(session: session, makeSetup: {
            self.ceremony($0, signer: TransportSigner(card: card), service: service, chain: chain)
        })
        onboarding.path = [.reading]
        await onboarding.scan()
        guard case .choice(let fresh) = onboarding.path.last else { Issue.record("expected A3"); return }
        onboarding.startNewAccount(with: fresh)
        let setup = try #require(onboarding.setup)
        #expect(onboarding.path.last == .yourName)
        setup.firstName = "Léo"
        onboarding.continueFromName()
        setup.cardName = "Jungle"
        onboarding.continueFromCard()
        #expect(onboarding.path.last == .confirmCreate, "La confirmation vient avant le PIN")
        onboarding.confirmCreate(.rehearsal)
        #expect(onboarding.path.last == .pickPIN)
        await setup.pinEnter("1234", "1234")
        #expect(setup.isShowingTapSheet, "PIN confirmé : la feuille du tap s'ouvre tout de suite")
        await eventually("le tap démarre tout seul après le PIN") { onboarding.path.last == .unlockCode }
        #expect(setup.scanAttempts == 1)
        #expect(setup.unlockCode == nil, "Pas de SET PIN, donc pas de PUK")
        let commands = card.sent.filter { $0.count > 1 }.map { $0[1] }
        #expect(!commands.contains(0x40), "SET PIN n'est jamais envoyé pendant la répétition")
        #expect(!commands.contains(0x44), "Carte sans PIN : pas de VERIFY PIN non plus")
        #expect(commands.filter { $0 == 0x18 }.count == 2, "Les deux signatures d'un même tap")
        await setup.create()
        #expect(chain.calls.isEmpty, "La répétition ne crée rien")

        onboarding.acknowledgeUnlockCode()
        #expect(onboarding.path.last == .setupCheck)
        await setup.check()
        guard case .rehearsalFailed(let problem) = setup.phase else { Issue.record("expected failure"); return }
        #expect(problem.kind == .couldntCheck)
        service.scenario = .success
        await setup.check()
        #expect(setup.report != nil, "« Try again » reprend avec les mêmes signatures")
        #expect(service.rehearseCount == 2)
        #expect(card.sent.filter { $0.count > 1 && $0[1] == 0x18 }.count == 2, "Pas de nouveau tap")
        onboarding.continueAfterCheck()
        #expect(onboarding.path.last == .welcome)
        onboarding.finishRehearsal()
        #expect(onboarding.path.isEmpty)
        #expect(onboarding.setup == nil)
        #expect(store.saveCount == 0)
        #expect(!session.hasAccount)
    }
    #endif

    // MARK: Aides

    private func choice(_ chip: ChipKind = .infineon2Go, kind: CardChoice.Kind = .fresh, pinActive: Bool = false) -> CardChoice {
        CardChoice(kind: kind, card: ChipKeyInfo(kind: chip, publicKey: chip == .duox ? Fixture.duoxKey : k1Key, pinActive: pinActive),
                   tokenID: 7, pocket: pocket, pocketIsEmpty: true)
    }

    /// La cérémonie sur un service factice ; la répétition à blanc est offerte dès que le service la sait faire.
    private func ceremony(
        _ choice: CardChoice? = nil,
        signer: ChipSigner,
        service: AccountSetupService = MockAccountSetupService(delay: .zero),
        session: AppSession? = nil,
        chain: AccountCreationChain = FakeAccountChain(),
        feeSetup: AccountSetupModel.FeeSetup? = nil
    ) -> AccountSetupModel {
        let choice = choice ?? self.choice()
        #if CHIMP_ADMIN
        return AccountSetupModel(
            choice: choice, service: service, creator: AccountCreator(chain: chain), signer: signer, session: session,
            rehearsal: service as? AccountRehearsing, feeSetup: feeSetup
        )
        #else
        return AccountSetupModel(
            choice: choice, service: service, creator: AccountCreator(chain: chain), signer: signer, session: session, feeSetup: feeSetup
        )
        #endif
    }

    /// Plan d'une carte Infineon, signature `set_owner` valable jusqu'au ledger 1000.
    private func plan() throws -> AccountSetupPlan {
        let account = try ChimpAccountClient.predictedAddress(deployer: ChimpNetworkConfig.testnet.legacyDeployer, publicKey: k1Key, network: .testnet)
        let setOwner = try PocketClient.declareSetOwner(
            pocket: pocket, newOwner: account, passphrase: ChimpNetworkConfig.testnet.passphrase, currentLedger: 880, nonce: 1
        )
        return AccountSetupPlan(
            card: ChipKeyInfo(kind: .infineon2Go, publicKey: k1Key, pinActive: false), pocket: pocket,
            accountSalt: ChimpAccountClient.salt(for: k1Key),
            account: account, challenge: Data(repeating: 0x5A, count: 32), setOwner: setOwner
        )
    }

    private func signatures() -> [ChipSignedDigest] {
        [.secp256k1(signature: Data(repeating: 0x11, count: 64)), .secp256k1(signature: Data(repeating: 0x22, count: 64))]
    }
}

/// La seule fausse chaîne de création : l'état de départ (déployé, relié à `plan()` de `RealOnboardingTests`, carte
/// listée), puis ce qui est « envoyé » ; une possession ou un lien qui échouent, ou un lien qui n'arrive jamais.
final class FakeAccountChain: AccountCreationChain {
    var deployed: Bool
    var linkedAccount: String?
    /// `false` : un compte déployé qui ne liste pas la carte.
    var hasTheCard = true
    var ledger: UInt32 = 900
    var possessionError: Error?
    var linkError: Error?
    /// `false` : le lien est « envoyé » mais la relecture ne le montre pas.
    var linkLandsOnChain = true
    private(set) var calls: [String] = []

    init(deployed: Bool = false, linked: Bool = false) {
        self.deployed = deployed
        if linked {
            linkedAccount = try! ChimpAccountClient.predictedAddress(
                deployer: ChimpNetworkConfig.testnet.legacyDeployer, publicKey: Fixture.infineonKey, network: .testnet
            )
        }
    }

    func verifyPossession(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws {
        calls.append("possession")
        if let possessionError { throw possessionError }
    }

    func isDeployed(_ account: String) async throws -> Bool { deployed }

    func deployAccount(_ plan: AccountSetupPlan) async throws -> String {
        calls.append("deploy")
        deployed = true
        return "deploy-hash"
    }

    /// Un tiroir qui n'a pas de propriétaire se possède lui-même, comme après l'enregistrement.
    func pocketOwner(_ pocket: String) async throws -> String { linkedAccount ?? pocket }

    func latestLedger() async throws -> UInt32 { ledger }

    func linkCard(_ plan: AccountSetupPlan, signed: ChipSignedDigest) async throws -> String {
        calls.append("link")
        if let linkError { throw linkError }
        if linkLandsOnChain { linkedAccount = plan.account }
        return "link-hash"
    }

    /// Comme sur la chaîne : le déploiement d'une naissance par carte liste déjà la carte.
    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool { hasTheCard && deployed }
}

/// Service dont la préparation échoue (réseau).
private struct FailingPrepareService: AccountSetupService {
    func prepare(card: ChipKeyInfo, pocket: String, fees: CardBirthFees?) async throws -> AccountSetupPlan {
        throw StellarError.rpc("The request timed out.")
    }
}
