import Foundation
import Testing
import stellarsdk
@testable import ChimpDAO

/// Un Main que seules des passkeys signent se gère et paie lui-même, sur testnet : il naît avec une passkey dont le
/// compte de frais (sortie PRF) est ouvert par friendbot et le déploie, celle-ci approuve l'ajout d'une seconde, la
/// seconde le retrait de la première, puis l'excédent du compte de frais part au Main, et le Main le recharge. Le
/// contrat vérifie de vraies signatures P-256 ; seul l'authentificateur est logiciel (pas de feuille du système dans
/// un test). Lancer avec `TEST_RUNNER_CHIMP_TESTNET=1` : il dépense du testnet.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: ProcessInfo.processInfo.environment["CHIMP_TESTNET"] == "1"))
struct PasskeyMainSigningStory {
    @Test("Main sans carte : sa passkey approuve l'ajout d'une seconde, la seconde le retrait de la première, puis un paiement")
    func passkeyOnlyMainManagesItsPasskeys() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        let authenticator = SoftwarePasskeys()
        var birth = PasskeyAccountBirth.live(session: session, authenticator: authenticator)
        birth.fundingPoll = .seconds(1)
        let born = try await birth.run()
        defer { FeeKeyVault.shared.forget(born.account) }
        let first = born.signer.publicKey
        // Le compte de frais vient de la passkey et a déployé le Main : l'adresse en dépend.
        let fees = FeeAccounts(config: config, authenticator: authenticator)
        var fee = try #require(try await fees.known(for: born.account))

        // Une connexion découvrable sur un autre téléphone (trousseau vide) retrouve le compte par la sortie PRF.
        FeeKeyVault.shared.forget(born.account)
        let outcome = try await PasskeySignIn(
            accounts: ChimpAccountClient(client: client, config: config), client: client, config: config, authenticator: authenticator
        ).run()
        guard case .signedIn(let signedIn) = outcome else { Issue.record("not signed in: \(outcome)"); return }
        #expect(signedIn.account == born.account)
        #expect(try await fees.known(for: born.account)?.address == fee.address)
        let service = ChainPasskeyChangeService(config: config)
        let change = { (mode: PasskeyChangeModel.Mode) in
            PasskeyChangeModel(
                mode: mode, account: born.account, session: session, signer: MockChipSigner(),
                authenticator: authenticator, service: service
            )
        }

        let add = change(.add)
        await add.start()
        #expect(add.problem == nil)
        #expect(add.screen == .done, "\(add.phase)")
        let afterAdd = try await service.passkeys(of: born.account).map(\.publicKey)
        #expect(afterAdd.count == 2 && afterAdd.contains(first))
        #expect(authenticator.signedWith.last == first)
        let second = try #require(afterAdd.first { $0 != first })

        authenticator.answerWith = second
        let remove = change(.remove(publicKey: first))
        // La passkey retirée est celle dont vient le compte de frais : le retrait le dit, et le passe d'abord à la
        // seconde, qui déverrouille le sien ; tout l'ancien y part, et c'est lui qui paie le retrait. La graine est
        // réécrite comme l'a gardée une version d'avant, sans dire de quelle passkey elle vient : à risque aussi.
        let oldSeed = try #require(try await FeeKeyVault.shared.seed(for: born.account))
        try FeeKeyVault.shared.save(seed: oldSeed, credential: Data(), for: born.account)
        // « Remove it » avant que la revue ait montré le risque (C2) : il est lu et montré, et rien n'est retiré.
        await remove.start()
        #expect(remove.feeAtRisk != nil && remove.canMoveFee)
        #expect(remove.screen != .done && !remove.isShowingPINSheet && !remove.isShowingTapSheet)
        #expect(authenticator.signedWith.last == first, "nothing approved")
        await remove.moveFeeAccount()
        #expect(remove.problem == nil && remove.feeAtRisk == nil)
        let moved = try #require(try await fees.known(for: born.account))
        #expect(moved.address != fee.address)
        #expect(try await TestnetFees.state(client, fee.address) { $0 == nil } == nil, "l'ancien compte de frais est fondu dans le nouveau")
        #expect(try #require(try await TestnetFees.state(client, moved.address) { $0 != nil }).balance > FeeAccount.keep)
        // La fusion arrivée mais sa confirmation perdue : la graine d'avant est encore gardée. Un nouvel essai garde la
        // nouvelle sans rien renvoyer, au lieu de demander des XLM pour un compte qui n'existe plus.
        try FeeKeyVault.shared.save(seed: oldSeed, credential: Data(), for: born.account)
        await remove.moveFeeAccount()
        #expect(remove.problem == nil)
        #expect(try await fees.known(for: born.account)?.address == moved.address)
        let secondCredential = try await service.passkeys(of: born.account).first { $0.publicKey == second }?.credentialID
        #expect(FeeKeyStore.item(born.account)?.credential == secondCredential)
        await remove.checkFeeAtRisk()
        #expect(remove.feeAtRisk == nil, "the fee account now comes from the passkey that stays")
        let removedFee = fee
        fee = moved
        await remove.start()
        #expect(remove.screen == .done, "\(remove.phase)")
        #expect(try await service.passkeys(of: born.account).map(\.publicKey) == [second])
        #expect(authenticator.signedWith.last == second)

        // Un paiement du Main, approuvé par sa passkey par le service d'envoi, comme Swap et Grow (`approveWithPasskey`). 0 XLM : le compte vient de naître
        // et n'a rien (le service refuse un montant nul, d'où `PaymentClient`), mais le contrat vérifie la signature
        // comme pour n'importe quel montant (`__check_auth` du transfert).
        let send = ChainSendService(session: session, signer: MockChipSigner(), authenticator: authenticator)
        let payments = PaymentClient(client: client, config: config)
        let xlm = try #require(try SACClient.stellarAssets(config: config).first { $0.code == "XLM" }?.contract)
        let payment = try await payments.prepare(from: .account(born.account), token: xlm, destination: config.legacyDeployer, units: 0)
        #expect(payment.approvers.route == .passkey)
        let approval = try await send.approveWithPasskey(digest: payment.digest, approvers: payment.approvers)
        #expect(send.approverName(approval) == Approval.passkeyName)
        // `submit` attend la confirmation : un hash rendu est une transaction incluse et réussie.
        let hash = try await payments.submit(payment, signed: approval, fee: fee)
        #expect(hash.count == 64)
        #expect(authenticator.signedWith.suffix(5) == [first, second, second, second, second], "ajout, passage du compte de frais et sa reprise, retrait, paiement")

        // Friendbot a mis 10 000 XLM sur le compte de frais : tout ce qui dépasse 5 XLM part au Main, une fois le
        // compte resté calme. Le calme est lu sur la chaîne ; on ne l'attend pas, on le constate au ledger d'après. Le Main
        // tient déjà des XLM : au loyer du testnet, ouvrir son premier solde coûte parfois plus d'1 XLM (8,3 le 2026-12-22),
        // et le renvoi ne part alors pas.
        try await TestnetFees.friendbot(born.account)
        let held = try #require(try await SACClient(client: client).balance(token: xlm, holder: born.account, source: try config.readAccount()))
        let state = try #require(try await client.feeAccountState(fee.address))
        let latest = Int(try await client.latestLedger())
        #expect(state.sweep(latestLedger: latest) == nil, "the account just paid: not quiet yet")
        let excess = try #require(state.sweep(latestLedger: state.lastModifiedLedger + FeeAccount.quietLedgers))
        #expect(try await client.moveToMain(fee, units: excess, main: born.account)?.count == 64)
        let after = try #require(try await client.feeAccountState(fee.address))
        // Il reste 5 XLM moins les frais de ce virement, que le testnet fait varier ; le Main reçoit tout l'excédent.
        #expect(after.balance <= FeeAccount.keep)
        #expect(try await SACClient(client: client).balance(token: xlm, holder: born.account, source: try config.readAccount()) == held + Decimal(excess))

        // La recharge : une Send ordinaire du Main vers le compte de frais, approuvée par la passkey. 5 XLM : une
        // recharge d'1 XLM n'a pas fait monter le solde une fois (cause non établie : frais du testnet ou lecture en retard).
        let refill = try await payments.prepare(from: .account(born.account), token: xlm, destination: fee.address, units: UInt64(FeeAccount.keep))
        let refillApproval = try await send.approveWithPasskey(digest: refill.digest, approvers: refill.approvers)
        let refillHash = try await payments.submit(refill, signed: refillApproval, fee: fee)
        let refilled = try #require(try await client.feeAccountState(fee.address)).balance
        #expect(refilled > after.balance, "\(after.balance) → \(refilled)")

        // Une opération de vault restée en attente, retrouvée partie depuis l'Activity : c'est le service du vault qui
        // la vérifie et écrit sa ligne de dépôt (celui d'Envoyer n'en écrit pas pour un vault). La transaction confirmée
        // est la recharge, présentée comme un dépôt : seul l'aiguillage est en jeu ici. La ligne s'écrit dans l'historique
        // du compte ouvert sur le téléphone.
        try session.signIn(account: born.account, passkeys: [])
        var trace = refill.trace
        trace.transactionHash = refillHash
        let vault = try #require(config.integrations?.defindexVaults.first)
        let pending = PendingSend(
            trace: trace, recipient: vault.vault, recipientName: vault.name, drawerTitle: "Main account",
            asset: SendAsset.xlm.rawValue, amount: 5, signedAt: .now,
            vault: PendingVault(action: VaultAction.deposit.rawValue, vaultName: vault.name, shares: nil, minimumReceived: nil)
        )
        try session.setPendingSend(pending)
        #expect(try await ChainActivityDataSource(session: session).checkPending(pending) == .sent(hash: refillHash))
        #expect(session.wallet.pendingSend == nil)
        #expect(session.activity.activity(of: born.account).records.contains { $0.hash == refillHash && $0.event == .vaultDeposit })

        // Le choix Managed, approuvé par sa passkey, puis un paiement : un Main qui suit la flotte se signe comme les
        // autres (signer d'abord ; la simulation « recording » échouerait, CLIENT-INTEGRATION §7). Puis retour à Manual.
        let updates = ChainUpdatesService(config: config, main: born.account)
        let chain = ContractUpdateClient(client: client, config: config)
        let fleet = try await FleetClient.readFleet(ChainFleetReader(client))
        // Un contrat qui n'est pas un compte (le factory lui-même) n'est jamais reconnu.
        #expect(!ChainCardResolver.isChimpAccount(try await chain.executable(of: config.contracts.factory), fleet: fleet.account, factory: config.contracts.factory))
        for managed in [true, false] {
            let flow = UpdateFlowModel(
                row: UpdatesModel.Row(subject: .account, address: born.account),
                target: UpdateTarget(kind: .account, address: born.account, wasmHash: "", managed: managed),
                session: session, signer: MockChipSigner(), authenticator: authenticator, service: updates
            )
            await flow.start()
            #expect(flow.problem == nil)
            let done: Bool = if case .done(.updated) = flow.screen { true } else { false }
            #expect(done, "\(flow.phase)")
            #expect(try await chain.upgradePolicy(born.account) == managed)
            let follows: Bool = if case .fleet = try await chain.executable(of: born.account) { true } else { false }
            #expect(follows == managed)
            #expect(try await !chain.owesPolicyApply(born.account), "Appliqué dans la foulée : rien n'est dû (#512 lu comme tel)")
            // Revue S-2 : la connexion par carte reconnaît ce Main comme un compte ChimpDAO, Managed comme Manual.
            #expect(ChainCardResolver.isChimpAccount(try await chain.executable(of: born.account), fleet: fleet.account, factory: config.contracts.factory))
            if managed {
                let payment = try await payments.prepare(from: .account(born.account), token: xlm, destination: config.legacyDeployer, units: 0)
                let approval = try await send.approveWithPasskey(digest: payment.digest, approvers: payment.approvers)
                #expect(try await payments.submit(payment, signed: approval, fee: fee).count == 64)
            }
        }

        // La passkey retirée n'ouvre plus rien. Son ancien compte de frais, fondu, ne tient rien : simple refus. Rouvert
        // (friendbot), ses XLM se rendent, sans toucher au compte de frais de ce téléphone.
        authenticator.answerWith = first
        let rescue = PasskeyOnboardingModel(session: AppSession(store: InMemoryLocalWalletStore(), config: config), authenticator: authenticator)
        await rescue.signIn()
        #expect(rescue.stranded == nil && rescue.failure != nil)
        try await TestnetFees.friendbot(removedFee.address)
        await rescue.signIn()
        #expect(rescue.stranded?.fee.address == removedFee.address)
        #expect(try await fees.known(for: born.account)?.address == fee.address, "the phone's own fee key is untouched")
        let wallet = try KeyPair.generateRandomKeyPair().accountId
        rescue.isOwnWallet = true
        rescue.recoveryDestination = wallet
        await rescue.recover()
        #expect(rescue.failure == nil && rescue.recoveredTo == wallet)
        #expect(try await TestnetFees.state(client, removedFee.address) { $0 == nil } == nil)
        #expect(try await client.feeAccountState(fee.address) != nil)
    }

    /// Revue A : un téléphone effacé entre le financement et le déploiement perd la note ; la passkey ne peut plus faire
    /// naître le compte (une assertion ne rend pas sa clé publique), mais ses XLM se rendent.
    @Test("Création jamais finie, téléphone effacé : la connexion par passkey le reconnaît, et tous ses XLM repartent vers un portefeuille de la personne, jamais sans qu'elle dise qu'il est à elle")
    func anUnfinishedBirthGivesItsXLMBack() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let authenticator = SoftwarePasskeys()
        let started = AppSession(store: InMemoryLocalWalletStore(), config: config)
        var birth = PasskeyAccountBirth.live(session: started, authenticator: authenticator)
        birth.fundingPoll = .seconds(1)
        // Commencée avec une carte : le compte vers lequel elle pointerait est celui que la note annonce.
        let (born, pocket) = (try await birth.cardBirthFees(), config.contracts.collection)
        let (note, fee) = (try #require(started.passkeyBirthNote), born.fee)
        let card = ChipKeyInfo(kind: .infineon2Go, publicKey: Fixture.infineonKey, pinActive: true)
        #expect(try await ChainAccountSetupService(config: config).prepare(card: card, pocket: pocket, fees: born).account == note.account)

        // Le téléphone qui a commencé garde sa note : il finit la création, rien n'est rendu.
        let here = PasskeyOnboardingModel(session: started, authenticator: authenticator)
        await here.signIn()
        #expect(here.stranded == nil && here.failure != nil)
        // De même pour l'ajout d'une passkey en cours sur ce téléphone : sa note dit de le finir.
        let adding = AppSession(store: InMemoryLocalWalletStore(), config: config)
        try adding.savePasskeyToAdd(PasskeyToAdd(account: note.account, credentialID: note.credentialID, publicKey: note.publicKey, paysFees: true))
        let addingHere = PasskeyOnboardingModel(session: adding, authenticator: authenticator)
        await addingHere.signIn()
        #expect(addingHere.stranded == nil && addingHere.failure != nil)

        // Réinstallée, l'app a perdu sa note ; la graine, elle, est restée au trousseau.
        #expect(try await FeeAccounts(config: config, authenticator: authenticator).known(for: note.account)?.address == fee.address)
        let model = PasskeyOnboardingModel(session: AppSession(store: InMemoryLocalWalletStore(), config: config), authenticator: authenticator)
        await model.signIn()
        #expect(model.stranded?.account == note.account)
        #expect(model.stranded?.fee.address == fee.address)

        // Une adresse qui n'existe pas encore : elle est ouverte au passage, et reçoit tout. Rien ne part tant que la
        // personne n'a pas dit que c'est son portefeuille.
        let destination = try KeyPair.generateRandomKeyPair().accountId
        model.recoveryDestination = destination
        await model.recover()
        #expect(model.recoveredTo == nil && model.stranded != nil)
        model.isOwnWallet = true
        await model.recover()
        #expect(model.failure == nil)
        #expect(model.recoveredTo == destination)
        #expect(try await TestnetFees.state(client, fee.address) { $0 == nil } == nil)
        #expect(try #require(try await TestnetFees.state(client, destination) { $0 != nil }).balance > FeeAccount.keep)
        #expect(FeeKeyStore.item(note.account) == nil, "the seed of a merged fee account is forgotten")
    }

    @Test("Création par passkey : « Not now » arrête l'attente des XLM, et la reprise finit le même compte avec la même passkey")
    func notNowKeepsTheBirth() async throws {
        let config = ChimpNetworkConfig.testnet
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        let model = PasskeyOnboardingModel(session: session, authenticator: SoftwarePasskeys())
        let creating = Task { await model.create() }
        while model.fundingAddress == nil { try await Task.sleep(for: .milliseconds(50)) }
        model.stopCreating()
        await creating.value
        #expect(model.failure == nil && model.createdAccount == nil)
        let note = try #require(session.passkeyBirthNote)
        defer { FeeKeyVault.shared.forget(note.account) }

        await model.create()
        #expect(model.failure == nil)
        #expect(model.createdAccount == note.account)
        #expect(try await SorobanClient(config: config).isDeployed(note.account))
    }

    @Test("Un dépôt de 1 XLM ouvre le compte de frais sans rien à dépenser : rien ne se signe, il ne se rend même pas, et la connexion par sa passkey dit comment le débloquer ; un millième de plus et il se rend ; ouvrir une adresse en coûte un XLM de plus")
    func aFeeAccountThatCannotPay() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let funder = try await TestnetFees.account()
        // Le compte de frais d'une passkey qui n'ouvre aucun compte (création jamais finie, note perdue).
        let authenticator = SoftwarePasskeys()
        let born = PasskeyAccountBirth.live(session: AppSession(store: InMemoryLocalWalletStore(), config: config), authenticator: authenticator)
        let (stuck, tiny, _) = try await born.feePasskey()
        defer { FeeKeyVault.shared.forget(stuck.account) }
        // Au stroop près : une fusion déclare `classicOperationFee` par opération.
        let fee = Int64(FeeAccount.classicOperationFee)
        func xlm(_ stroops: Int64) -> Decimal { Decimal(stroops) / 10_000_000 }
        let nearly = FeeAccount(keyPair: try KeyPair.generateRandomKeyPair())
        let two = FeeAccount(keyPair: try KeyPair.generateRandomKeyPair())
        let enough = FeeAccount(keyPair: try KeyPair.generateRandomKeyPair())
        let open = try Transaction(
            sourceAccount: try await client.source(paidBy: funder),
            operations: [
                try CreateAccountOperation(sourceAccountId: nil, destinationAccountId: tiny.address, startBalance: 1),
                try CreateAccountOperation(sourceAccountId: nil, destinationAccountId: nearly.address, startBalance: xlm(FeeAccount.openingBalance + fee)),
                try CreateAccountOperation(sourceAccountId: nil, destinationAccountId: two.address, startBalance: 2),
                try CreateAccountOperation(sourceAccountId: nil, destinationAccountId: enough.address, startBalance: xlm(2 * FeeAccount.openingBalance + 2 * fee)),
            ],
            memo: Memo.none, maxOperationFee: FeeAccount.classicOperationFee
        )
        _ = try await client.submitAndWait(try funder.sign(open, network: client.network))
        #expect(try #require(try await client.feeAccountState(tiny.address)).canPay == false)
        await #expect(throws: FeeAccountError.cannotPay(tiny.address)) { try await client.checkCanPay(tiny) }
        await #expect(throws: FeeAccountError.onlyReserve(tiny.address)) { try await client.mergeFeeAccount(tiny, into: funder.address) }
        let rescue = PasskeyOnboardingModel(session: AppSession(store: InMemoryLocalWalletStore(), config: config), authenticator: authenticator)
        await rescue.signIn()
        #expect(rescue.stranded?.fee.address == tiny.address && rescue.stranded?.state.spendable == 0, "\(rescue.phase)")
        // La fusion coûte ses propres frais, pas le plancher d'une transaction de l'app : un millième au-dessus de la réserve suffit.
        try await client.mergeFeeAccount(nearly, into: funder.address)
        #expect(try await TestnetFees.state(client, nearly.address) { $0 == nil } == nil)
        // Rien ne se prépare pour un tap de carte quand le compte de frais ne paierait pas : lier, ajouter, retirer une
        // carte, mettre à jour.
        let broke: FeePayer = { _ in tiny }
        let anyAccount = config.contracts.factory
        let card = ChipKeyInfo(kind: .infineon2Go, publicKey: MockChipReader.secp256k1Key, pinActive: true)
        let cards = ChainAddCardService(config: config, payer: broke)
        await #expect(throws: FeeAccountError.cannotPay(tiny.address)) { try await cards.declareLink(pocket: anyAccount, account: anyAccount) }
        await #expect(throws: FeeAccountError.cannotPay(tiny.address)) {
            try await cards.prepareAddCard(account: anyAccount, newCard: card.publicKey, curve: card.curve)
        }
        await #expect(throws: FeeAccountError.cannotPay(tiny.address)) {
            try await ChainRemoveCardService(config: config, payer: broke)
                .prepareRemoveCard(account: anyAccount, card: card.publicKey, signer: .theCardItself)
        }
        await #expect(throws: FeeAccountError.cannotPay(tiny.address)) {
            try await ChainUpdatesService(config: config, main: anyAccount, payer: broke)
                .prepare(UpdateTarget(kind: .account, address: anyAccount, wasmHash: "", managed: nil), pocketCard: nil)
        }
        try await client.checkCanPay(two)

        let fresh = try KeyPair.generateRandomKeyPair().accountId
        await #expect(throws: FeeAccountError.tooLittleToOpen) { try await client.mergeFeeAccount(two, into: fresh) }
        try await client.mergeFeeAccount(enough, into: fresh)
        #expect(try await TestnetFees.state(client, enough.address) { $0 == nil } == nil)
        #expect(try #require(try await TestnetFees.state(client, fresh) { $0 != nil }).balance >= FeeAccount.openingBalance)
        try await client.mergeFeeAccount(two, into: funder.address)
        #expect(try await TestnetFees.state(client, two.address) { $0 == nil } == nil)
    }

    /// Ce qui arrive quand le code d'un Main ou d'une carte a expiré : la transaction qui en a besoin en paie le retour, des
    /// dizaines d'XLM sur mainnet, plus que ce que le compte de frais tient. Ici c'est le compte de frais qui est presque vide :
    /// la même chose, sans attendre qu'un code expire.
    @Test("Des frais au-dessus de ce que tient le compte de frais : rien ne part, l'app dit combien envoyer ; ces XLM y restent, sans repartir au Main, et la même création passe")
    func feesAboveWhatTheFeeAccountHolds() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let accounts = ChimpAccountClient(client: client, config: config)
        let funder = try await TestnetFees.account()
        func pay(_ operation: stellarsdk.Operation) async throws {
            let transaction = try Transaction(
                sourceAccount: try await client.source(paidBy: funder), operations: [operation],
                memo: Memo.none, maxOperationFee: FeeAccount.classicOperationFee
            )
            _ = try await client.submitAndWait(try funder.sign(transaction, network: client.network))
        }
        // Un millième au-dessus de sa réserve : moins que n'importe quelle transaction Soroban.
        let fee = FeeAccount(keyPair: try KeyPair.generateRandomKeyPair())
        try await pay(try CreateAccountOperation(
            sourceAccountId: nil, destinationAccountId: fee.address,
            startBalance: Decimal(FeeAccount.openingBalance + Int64(FeeAccount.classicOperationFee)) / 10_000_000
        ))
        let opened = try #require(try await client.feeAccountState(fee.address))

        let head = try PasskeyAccountBirth.birthWasmHash(
            chain: try await FleetClient.readFleet(ChainFleetReader(client)).account, published: config.contracts.accountCode
        )
        let passkey = SoftwarePasskeys().signer()
        let salt = SorobanAuth.randomBytes(count: 32)
        func create() async throws -> String { try await accounts.ensureAccount(passkeys: [passkey], salt: salt, wasmHash: head, fee: fee).address }

        let refusal = await #expect(throws: FeeAccountError.self) { try await create() }
        guard case .needsMore(fee.address, let declared, let add, _) = refusal else { Issue.record("\(String(describing: refusal))"); return }
        #expect(declared > opened.spendable && declared <= FeeAccount.cap)
        #expect(try await client.feeAccountState(fee.address) == opened, "nothing was sent")

        try await pay(try PaymentOperation(
            sourceAccountId: nil, destinationAccountId: fee.address, asset: Asset(type: AssetType.ASSET_TYPE_NATIVE)!,
            amount: Decimal(FeeAccount.wholeXLM(add))
        ))
        // Assez, et resté calme assez longtemps, pour repartir au Main ; mais la création les attend.
        let toppedUp = try #require(try await TestnetFees.state(client, fee.address) { $0?.balance != opened.balance })
        #expect(toppedUp.balance - FeeAccount.keep >= FeeAccount.sweepAtLeast)
        #expect(toppedUp.sweep(latestLedger: toppedUp.lastModifiedLedger + FeeAccount.quietLedgers) == nil)
        #expect(try await client.isDeployed(try await create()))
    }

    /// Un Main né comme le faisait l'app publiée : une passkey, déployé par un payeur (le compte de frais des histoires)
    /// que ce téléphone ne connaît pas.
    private func legacyMain(_ passkey: PasskeySigner, accounts: ChimpAccountClient, client: ChimpDAO.SorobanClient) async throws -> String {
        let wasmHash = try PasskeyAccountBirth.birthWasmHash(
            chain: try await FleetClient.readFleet(ChainFleetReader(client)).account, published: ChimpNetworkConfig.testnet.contracts.accountCode
        )
        return try await accounts.ensureAccount(
            passkeys: [passkey], salt: SorobanAuth.randomBytes(count: 32), wasmHash: wasmHash, fee: try await TestnetFees.account()
        ).address
    }

    @Test("Main d'avant les comptes de frais : sa passkey déverrouille son compte de frais, l'ajout d'une passkey attend ses XLM avant toute approbation, puis il paie, et le même compte sur un autre téléphone, jusqu'à sa fermeture vers un portefeuille de la personne")
    func mainFromBeforeFeeAccountsSetsUpItsFeeAccount() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let accounts = ChimpAccountClient(client: client, config: config)
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        let authenticator = SoftwarePasskeys()
        let original = authenticator.signer()
        let main = try await legacyMain(original, accounts: accounts, client: client)
        let fees = FeeAccounts(config: config, authenticator: authenticator)
        #expect(try await fees.known(for: main) == nil)

        // Ajouter une passkey : la passkey d'origine, présente ici, déverrouille d'abord le compte de frais. Il est vide :
        // l'écran le montre, et rien n'est approuvé ni envoyé.
        let service = ChainPasskeyChangeService(config: config)
        let add = PasskeyChangeModel(
            mode: .add, account: main, session: session, signer: MockChipSigner(), authenticator: authenticator, service: service
        )
        await add.start()
        let fee = try #require(try await fees.known(for: main))
        #expect(add.fundingAddress == fee.address)
        #expect(add.screen == .review && add.problem == nil)
        #expect(authenticator.signedWith == [original.publicKey], "only the unlock")
        #expect(try await service.passkeys(of: main).map(\.publicKey) == [original.publicKey])

        // Les XLM arrivent (friendbot) : l'ajout reprend, approuvé par la passkey d'origine, payé par le compte de frais.
        await add.waitForFunding()
        #expect(add.screen == .done, "\(add.phase)")
        #expect(add.fundingAddress == nil)
        #expect(try await service.passkeys(of: main).count == 2)
        #expect(authenticator.signedWith.last == original.publicKey)

        // Un autre téléphone où la passkey d'origine est synchronisée : « Set up » y retrouve le même compte, déjà financé.
        FeeKeyVault.shared.forget(main)
        authenticator.answerWith = original.publicKey
        let other = try await fees.payer(for: main)
        #expect(other.address == fee.address)
        let payments = PaymentClient(client: client, config: config)
        let xlm = try #require(try SACClient.stellarAssets(config: config).first { $0.code == "XLM" }?.contract)
        let payment = try await payments.prepare(from: .account(main), token: xlm, destination: config.legacyDeployer, units: 0)
        let send = ChainSendService(session: session, signer: MockChipSigner(), authenticator: authenticator)
        let approval = try await send.approveWithPasskey(digest: payment.digest, approvers: payment.approvers)
        #expect(try await payments.submit(payment, signed: approval, fee: other).count == 64)

        // Settings › Close fee account : jamais vers ce qui n'est pas une adresse G ; tout part vers un portefeuille de la
        // personne, et ce téléphone l'oublie : « Set up » en refera un.
        await #expect(throws: FeeAccountError.notAnAddress) { try await fees.close(other, of: main, into: "my exchange") }
        await #expect(throws: FeeAccountError.notAnAddress) { try await fees.close(other, of: main, into: other.address) }
        let wallet = try KeyPair.generateRandomKeyPair().accountId
        // Le réseau ne répond pas : rien n'est fermé, la graine reste.
        let offline = ChimpNetworkConfig(
            network: config.network, passphrase: config.passphrase,
            endpoints: .init(rpc: URL(string: "https://invalid.invalid")!, horizon: config.endpoints.horizon, explorer: config.endpoints.explorer, friendbot: nil),
            contracts: config.contracts, legacyDeployer: config.legacyDeployer, usdcIssuer: config.usdcIssuer, usdcFaucet: nil, features: config.features
        )
        await #expect(throws: (any Error).self) { try await FeeAccounts(config: offline, authenticator: authenticator).close(other, of: main, into: wallet) }
        #expect(try await fees.known(for: main)?.address == other.address, "Une lecture ratée ne dit pas le compte fondu")
        // La fusion a abouti mais sa confirmation s'est perdue : la graine est encore là. Le nouvel essai voit le compte
        // disparu, ferme sans rien envoyer, et oublie la graine.
        try await client.mergeFeeAccount(other, into: wallet)
        #expect(try await TestnetFees.state(client, other.address) { $0 == nil } == nil)
        #expect(try await fees.known(for: main)?.address == other.address)
        try await fees.close(other, of: main, into: " \(wallet)\n")
        #expect(try #require(try await TestnetFees.state(client, wallet) { $0 != nil }).balance > FeeAccount.keep)
        #expect(try await fees.known(for: main) == nil)
    }

    @Test("Main dont aucune passkey n'est sur cet iPhone : déverrouiller son compte de frais ne montre aucune feuille sans issue, et « Set up » mène droit à la création d'une passkey ici, avec son propre compte de frais à financer")
    func noPasskeyHereLeadsToCreatingOne() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let accounts = ChimpAccountClient(client: client, config: config)
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        // La passkey du Main est sur un autre appareil ; cet iPhone n'en a aucune.
        let elsewhere = SoftwarePasskeys()
        let main = try await legacyMain(elsewhere.signer(), accounts: accounts, client: client)
        defer { FeeKeyVault.shared.forget(main) }
        let here = SoftwarePasskeys()
        let fees = FeeAccounts(config: config, authenticator: here)

        // Le premier déverrouillage (celui d'un envoi, ou de « Set up ») échoue tout de suite en `.notHere` : c'est ce qui
        // mène à la création, au lieu de la feuille « un appareil proche ».
        do {
            _ = try await fees.payer(for: main)
            Issue.record("unlocked with no passkey of the Main on this iPhone")
        } catch let error as PasskeyError {
            #expect(error.fault == .notHere, "\(error)")
        }
        #expect(try await fees.known(for: main) == nil && here.signedWith.isEmpty)
        // Un ajout de carte, avant le tap : l'écran dit de mettre en place le compte de frais, pas « réseau ».
        do {
            _ = try await ChainAddCardService(config: config, payer: fees.payer).declareLink(pocket: main, account: main)
            Issue.record("prepared a card tap with no fee account")
        } catch {
            #expect(FeeAccountError.wording(error) == FeeAccountError.notSetUp.localizedDescription, "\(error)")
        }

        // L'ajout : une seule passkey créée ici, dont vient le compte de frais qu'on montre à financer ; rien n'est approuvé.
        let add = PasskeyChangeModel(
            mode: .add, account: main, session: session, signer: MockChipSigner(), authenticator: here,
            service: ChainPasskeyChangeService(config: config)
        )
        await add.start()
        let fee = try #require(try await fees.known(for: main))
        #expect(add.problem == nil)
        #expect(add.fundingAddress == fee.address)
        #expect(session.passkeyToAdd?.paysFees == true)
        #expect(FeeKeyStore.item(main)?.credential == session.passkeyToAdd?.credentialID)
        #expect(here.signedWith.isEmpty, "nothing approved before the XLM arrive")
    }

    @Test("Revue S-2 : une passkey dont la poignée nomme un contrat déployé qui n'est pas un compte ChimpDAO n'ouvre rien, et ne laisse aucun compte de frais sur ce téléphone")
    func passkeyNamingAForeignContractOpensNothing() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let foreign = config.contracts.collection
        let planted = SoftwarePasskeys()
        _ = try await planted.createPasskey(
            userHandle: try PasskeyWebAuthn.userHandle(salt: SorobanAuth.randomBytes(count: 32), account: foreign), displayName: "planted"
        )
        await #expect(throws: PasskeySignInError.unrecognisedAccount(account: foreign)) {
            try await PasskeySignIn(
                accounts: ChimpAccountClient(client: client, config: config), client: client, config: config, authenticator: planted
            ).run()
        }
        #expect(FeeKeyStore.item(foreign) == nil)
    }
}
