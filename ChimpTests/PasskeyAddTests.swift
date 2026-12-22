import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Ajouter une passkey à un Main, quand la feuille du système se referme en route. L'ajout lui-même, financement compris,
/// est raconté sur testnet (`PasskeyMainSigningStory`), où la passkey rend toujours sa sortie PRF à la création.
@MainActor
struct PasskeyAddTests {
    @Test("Main sans compte de frais ici : il vient de la passkey ajoutée. La feuille refermée avant qu'elle le rende : l'essai suivant le redemande à la même, sans en créer une seconde. Un téléphone restauré, qui a la note sans la graine, le retrouve par elle")
    func theAddedPasskeyKeepsItsFeeAccount() async throws {
        let config = ChimpNetworkConfig.testnet
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        let account = try ChimpAccountClient.predictedAddress(deployer: config.legacyDeployer, salt: SorobanAuth.randomBytes(count: 32), network: .testnet)
        defer { FeeKeyVault.shared.forget(account) }
        // Un authentificateur qui ne rend la sortie PRF qu'à une assertion, et une feuille refermée.
        let closed = PasskeyError(fault: .cancelled, reason: "closed")
        let answer = PasskeyAssertion(
            credentialID: PasskeyCoreTests.credentialID, authenticatorData: Data(), clientDataJSON: Data(), signature: Data(),
            userHandle: nil, prfOutput: Data(repeating: 0x07, count: 32)
        )
        let here = MockPasskeyAuthenticator(
            registration: .success(PasskeyAttestation.Registration(
                publicKey: PasskeyCoreTests.key, credentialID: PasskeyCoreTests.credentialID, relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash()
            )),
            assertion: .failure(closed)
        )
        func add() -> PasskeyChangeModel {
            PasskeyChangeModel(mode: .add, account: account, session: session, signer: MockChipSigner(), authenticator: here, service: MockPasskeyChangeService())
        }
        let first = add()
        await first.start()
        #expect(first.problem == nil && session.passkeyToAdd?.paysFees == nil && FeeKeyStore.address(for: account) == nil)
        here.assertionResult = .success(answer)
        await first.start()
        let note = try #require(session.passkeyToAdd)
        let fee = try #require(FeeKeyStore.address(for: account))
        #expect(here.createdCount == 1 && note.publicKey == PasskeyCoreTests.key && note.paysFees == true)

        // Restauré d'une sauvegarde : la feuille refermée laisse la note, la suivante redonne le même compte de frais.
        FeeKeyVault.shared.forget(account)
        here.assertionResult = .failure(closed)
        await add().start()
        #expect(session.passkeyToAdd == note && FeeKeyStore.address(for: account) == nil)
        here.assertionResult = .success(answer)
        await add().start()
        #expect(session.passkeyToAdd == note && FeeKeyStore.address(for: account) == fee && here.createdCount == 1)
    }
}
