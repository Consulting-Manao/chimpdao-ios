import CryptoKit
import Foundation
import Testing
import stellarsdk
@testable import ChimpDAO

/// Ajouter une passkey à un Main, sur la chaîne du simulateur. La passkey notée pour l'ajout vit dans le fichier du
/// portefeuille, qu'une sauvegarde restaure (revue de sécurité, variante de H4-c).
@MainActor
struct PasskeyAddTests {
    private let config = ChimpNetworkConfig.testnet
    private let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
    /// La clé de quelqu'un d'autre, écrite dans le fichier.
    private let stranger = P256.Signing.PrivateKey().publicKey.x963Representation

    @Test("Une passkey notée pour un ajout se reprend sans rien redemander ; une clé remplacée dans le fichier, ou une note que le compte de frais n'a pas signée, fait créer une nouvelle passkey, et seule elle arrive sur le Main")
    func aNotedPasskeyIsAddedOnlyAsItsFeeAccountSignedIt() async throws {
        let account = try aMain()
        // Un compte de frais déjà connu : c'est lui qui paie l'ajout.
        try FeeKeyVault.shared.save(seed: Data(repeating: 0x09, count: 32), credential: Data(), for: account)
        defer { FeeKeyVault.shared.forget(account) }
        let here = SoftwarePasskeys()
        let original = here.signer()
        let chain = MockPasskeyChangeService(passkeys: [original])

        // La passkey est créée et notée ; la personne s'arrête à la revue, puis revient : la même, sans Face ID.
        await add(to: account, here, chain).start()
        let made = try #require(session.passkeyToAdd)
        await add(to: account, here, chain).start()
        #expect(session.passkeyToAdd == made && here.signedWith.isEmpty)

        // Le fichier changé, puis une note écrite avant la signature : oubliées, une nouvelle passkey est créée.
        var altered = made
        altered.publicKey = stranger
        var unsigned = made
        unsigned.binding = nil
        var last = made
        var model = add(to: account, here, chain)
        for written in [altered, unsigned] {
            try session.savePasskeyToAdd(written)
            model = add(to: account, here, chain)
            await model.start()
            let next = try #require(session.passkeyToAdd)
            #expect(![stranger, made.publicKey, last.publicKey].contains(next.publicKey))
            last = next
        }

        // Approuvé par la passkey d'origine : le Main liste la nouvelle passkey, jamais la clé du fichier.
        await model.signWithPasskey()
        #expect(model.screen == .done, "\(model.phase)")
        #expect(try await chain.passkeys(of: account).map(\.publicKey) == [original.publicKey, last.publicKey])
    }

    @Test("Main sans compte de frais ici : il vient de la passkey ajoutée. La feuille refermée avant qu'elle le rende : l'essai suivant la redemande à la même, sans en créer une seconde. Un téléphone restauré, qui a la note sans la graine, le retrouve par elle, si la note est intacte")
    func theAddedPasskeyKeepsItsFeeAccount() async throws {
        let account = try aMain()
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
        let chain = MockPasskeyChangeService()
        let first = add(to: account, here, chain)
        await first.start()
        #expect(first.problem == nil && session.passkeyToAdd == nil && FeeKeyStore.address(for: account) == nil)
        here.assertionResult = .success(answer)
        await first.start()
        let note = try #require(session.passkeyToAdd)
        let fee = try #require(FeeKeyStore.address(for: account))
        #expect(here.createdCount == 1 && note.paysFees == true)

        // Restauré d'une sauvegarde : la feuille refermée laisse la note, la suivante redonne le même compte de frais.
        FeeKeyVault.shared.forget(account)
        here.assertionResult = .failure(closed)
        await add(to: account, here, chain).start()
        #expect(session.passkeyToAdd == note && FeeKeyStore.address(for: account) == nil)
        here.assertionResult = .success(answer)
        await add(to: account, here, chain).start()
        #expect(session.passkeyToAdd == note && FeeKeyStore.address(for: account) == fee && here.createdCount == 1)

        // Restauré d'un fichier changé : la clé d'un autre n'est pas reprise.
        FeeKeyVault.shared.forget(account)
        var altered = note
        altered.publicKey = stranger
        try session.savePasskeyToAdd(altered)
        await add(to: account, here, chain).start()
        #expect(session.passkeyToAdd?.publicKey == PasskeyCoreTests.key && here.createdCount == 2)
    }

    private func aMain() throws -> String {
        try ChimpAccountClient.predictedAddress(deployer: config.legacyDeployer, salt: SorobanAuth.randomBytes(count: 32), network: .testnet)
    }

    private func add(to account: String, _ authenticator: any PasskeyAuthenticator, _ chain: MockPasskeyChangeService) -> PasskeyChangeModel {
        PasskeyChangeModel(mode: .add, account: account, session: session, signer: MockChipSigner(), authenticator: authenticator, service: chain)
    }
}
