import CryptoKit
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

        // Un paiement du Main, approuvé par sa passkey. 0 XLM : le compte vient de naître et n'a rien, mais le contrat
        // vérifie la signature comme pour n'importe quel montant (`__check_auth` du transfert).
        let payments = PaymentClient(client: client, config: config)
        let xlm = try #require(try SACClient.stellarAssets(config: config).first { $0.code == "XLM" }?.contract)
        let payment = try await payments.prepareFromAccount(account: born.account, token: xlm, destination: config.feePayer, units: 0)
        #expect(payment.approvers.route == .passkey && payment.approvers.passkeys.map(\.publicKey) == [second])
        let approval = try await PasskeyMainSigning.sign(digest: payment.digest, approvers: payment.approvers, authenticator: authenticator)
        // `submit` attend la confirmation : un hash rendu est une transaction incluse et réussie.
        let hash = try await payments.submit(payment, signed: approval, feeSigner: WorkerFeeSigner(url: config.feeSignerURL))
        #expect(hash.count == 64)
        #expect(authenticator.signedWith == [first, second, second])
    }
}

/// Un authentificateur en logiciel : de vraies clés P-256, des réponses WebAuthn que le contrat accepte (§5.5).
@MainActor
private final class SoftwarePasskeys: PasskeyAuthenticator {
    private var keys: [Data: P256.Signing.PrivateKey] = [:]
    /// La passkey qui répond quand plusieurs sont permises ; sinon la première.
    var answerWith: Data?
    private(set) var signedWith: [Data] = []

    func createPasskey(userHandle: Data, displayName: String) async throws(PasskeyError) -> PasskeyAttestation.Registration {
        let key = P256.Signing.PrivateKey()
        let credentialID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        keys[credentialID] = key
        return PasskeyAttestation.Registration(
            publicKey: key.publicKey.x963Representation, credentialID: credentialID,
            relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash()
        )
    }

    func assertion(challenge: Data, allowedCredentialIDs: [Data]) async throws(PasskeyError) -> PasskeyAssertion {
        let allowed = allowedCredentialIDs.compactMap { id in keys[id].map { (id, $0) } }
        guard let (credentialID, key) = allowed.first(where: { $0.1.publicKey.x963Representation == answerWith }) ?? allowed.first else {
            throw .invalid("no allowed passkey on this authenticator")
        }
        let authenticatorData = PasskeyWebAuthn.relyingPartyIDHash()
            + Data([PasskeyWebAuthn.flagUserPresent | PasskeyWebAuthn.flagUserVerified]) + Data(count: 4)
        let clientDataJSON = PasskeyWebAuthn.clientDataPrefix(challenge: challenge) + Data(#","origin":"https://chimpdao.xyz"}"#.utf8)
        let signed = authenticatorData + Data(SHA256.hash(data: clientDataJSON))
        let der = try! key.signature(for: signed).derRepresentation
        signedWith.append(key.publicKey.x963Representation)
        return PasskeyAssertion(
            credentialID: credentialID, authenticatorData: authenticatorData, clientDataJSON: clientDataJSON,
            signature: try PasskeyWebAuthn.lowSSignature(fromDER: der), userHandle: nil
        )
    }
}
