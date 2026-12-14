import Foundation
import Testing
@testable import ChimpDAO

/// Un Main que seules des passkeys signent se gère et paie lui-même, sur testnet : il naît avec une passkey, celle-ci
/// approuve l'ajout d'une seconde, la seconde approuve le retrait de la première, puis un paiement. Le contrat vérifie de vraies signatures
/// P-256 ; seul l'authentificateur est logiciel (pas de feuille du système dans un test). Lancer avec
/// `TEST_RUNNER_CHIMP_TESTNET=1` : il dépense du testnet par le serveur de frais.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CHIMP_TESTNET"] == "1"))
struct PasskeyMainSigningStory {
    @Test("Main sans carte : sa passkey approuve l'ajout d'une seconde, la seconde le retrait de la première, puis un paiement")
    func passkeyOnlyMainManagesItsPasskeys() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        let authenticator = SoftwarePasskeys()
        let born = try await PasskeyAccountBirth(
            accounts: ChimpAccountClient(client: client, config: config),
            client: client,
            config: config,
            authenticator: authenticator,
            feeSigner: WorkerFeeSigner(url: config.feeSignerURL),
            fleetReader: ChainFleetReader(reader: SimulationReader(client: client, source: config.feePayer), factory: config.contracts.factory),
            readNote: { session.passkeyBirthNote },
            writeNote: { try session.savePasskeyBirthNote($0) }
        ).run()
        let first = born.signer.publicKey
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
        #expect(authenticator.signedWith == [first])
        let second = try #require(afterAdd.first { $0 != first })

        authenticator.answerWith = second
        let remove = change(.remove(publicKey: first))
        await remove.start()
        #expect(remove.screen == .done, "\(remove.phase)")
        #expect(try await service.passkeys(of: born.account).map(\.publicKey) == [second])
        #expect(authenticator.signedWith == [first, second])

        // Un paiement du Main, approuvé par sa passkey par le service d'envoi, comme Swap et Grow (`approveWithPasskey`). 0 XLM : le compte vient de naître
        // et n'a rien (le service refuse un montant nul, d'où `PaymentClient`), mais le contrat vérifie la signature
        // comme pour n'importe quel montant (`__check_auth` du transfert).
        let send = ChainSendService(session: session, signer: MockChipSigner(), authenticator: authenticator)
        let payments = PaymentClient(client: client, config: config)
        let xlm = try #require(try SACClient.stellarAssets(config: config).first { $0.code == "XLM" }?.contract)
        let payment = try await payments.prepare(from: .account(born.account), token: xlm, destination: config.feePayer, units: 0)
        #expect(payment.approvers.route == .passkey)
        let approval = try await send.approveWithPasskey(digest: payment.digest, approvers: payment.approvers)
        #expect(send.approverName(approval) == Approval.passkeyName)
        // `submit` attend la confirmation : un hash rendu est une transaction incluse et réussie.
        let hash = try await payments.submit(payment, signed: approval, feeSigner: WorkerFeeSigner(url: config.feeSignerURL))
        #expect(hash.count == 64)
        #expect(authenticator.signedWith == [first, second, second])

        // Le choix Managed, approuvé par sa passkey, puis un paiement : un Main qui suit la flotte se signe comme les
        // autres (signer d'abord ; la simulation « recording » échouerait, CLIENT-INTEGRATION §7). Puis retour à Manual.
        let updates = ChainUpdatesService(config: config)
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
                let payment = try await payments.prepare(from: .account(born.account), token: xlm, destination: config.feePayer, units: 0)
                let approval = try await send.approveWithPasskey(digest: payment.digest, approvers: payment.approvers)
                #expect(try await payments.submit(payment, signed: approval, feeSigner: WorkerFeeSigner(url: config.feeSignerURL)).count == 64)
            }
        }
    }
}
