import Foundation
import Testing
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
        let first = born.signer.publicKey
        // Le compte de frais vient de la passkey et a déployé le Main : l'adresse en dépend.
        let fees = FeeAccounts(config: config, authenticator: authenticator)
        let fee = try #require(fees.known(for: born.account))

        // Une connexion découvrable sur un autre téléphone (trousseau vide) retrouve le compte par la sortie PRF.
        FeeKeyStore.eraseAll()
        let signedIn = try await PasskeySignIn(
            accounts: ChimpAccountClient(client: client, config: config), client: client, config: config, authenticator: authenticator
        ).run()
        #expect(signedIn.account == born.account)
        #expect(fees.known(for: born.account)?.address == fee.address)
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
        let hash = try await payments.submit(payment, signed: approval, feeSigner: fee)
        #expect(hash.count == 64)
        #expect(authenticator.signedWith.suffix(3) == [first, second, second])

        // Friendbot a mis 10 000 XLM sur le compte de frais : tout ce qui dépasse 5 XLM part au Main, une fois le
        // compte resté calme. Le calme est lu sur la chaîne ; on ne l'attend pas, on le constate au ledger d'après.
        let state = try #require(try await client.feeAccountState(fee.address))
        let latest = Int(try await client.latestLedger())
        #expect(state.sweep(latestLedger: latest) == nil, "the account just paid: not quiet yet")
        let excess = try #require(state.sweep(latestLedger: state.lastModifiedLedger + FeeAccount.quietLedgers))
        #expect(try await client.moveToMain(fee, units: excess, main: born.account).count == 64)
        let after = try #require(try await client.feeAccountState(fee.address))
        #expect(after.balance <= FeeAccount.keep && after.balance > FeeAccount.keep - FeeAccount.sweepAtLeast)

        // La recharge : une Send ordinaire du Main vers le compte de frais, approuvée par la passkey.
        let refill = try await payments.prepare(from: .account(born.account), token: xlm, destination: fee.address, units: UInt64(FeeAccount.sweepAtLeast))
        let refillApproval = try await send.approveWithPasskey(digest: refill.digest, approvers: refill.approvers)
        #expect(try await payments.submit(refill, signed: refillApproval, feeSigner: fee).count == 64)
        #expect(try #require(try await client.feeAccountState(fee.address)).balance > after.balance)

        // Le choix Managed, approuvé par sa passkey, puis un paiement : un Main qui suit la flotte se signe comme les
        // autres (signer d'abord ; la simulation « recording » échouerait, CLIENT-INTEGRATION §7). Puis retour à Manual.
        let updates = ChainUpdatesService(config: config, main: born.account)
        let chain = ContractUpdateClient(client: client, config: config)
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
            if managed {
                let payment = try await payments.prepare(from: .account(born.account), token: xlm, destination: config.legacyDeployer, units: 0)
                let approval = try await send.approveWithPasskey(digest: payment.digest, approvers: payment.approvers)
                #expect(try await payments.submit(payment, signed: approval, feeSigner: fee).count == 64)
            }
        }
    }
}
