import CryptoKit
import Foundation
import Testing
import stellarsdk
@testable import ChimpDAO

/// Ajouter une passkey à un Main, sur la chaîne du simulateur. La passkey notée pour l'ajout vit dans le fichier du
/// portefeuille, qu'une sauvegarde restaure (revue de sécurité, variante de H4-c).
@MainActor
struct PasskeyAddTests {
    @Test("Une passkey notée pour un ajout n'est reprise que si elle signe ici avec la clé notée ; une clé remplacée dans le fichier, ou une passkey qui n'est plus là, fait créer une nouvelle passkey, et seule elle arrive sur le Main")
    func aNotedPasskeyIsAddedOnlyIfItSignsHere() async throws {
        let config = ChimpNetworkConfig.testnet
        let account = try ChimpAccountClient.predictedAddress(
            deployer: config.legacyDeployer, salt: SorobanAuth.randomBytes(count: 32), network: .testnet
        )
        // Un compte de frais déjà connu : c'est lui qui paie l'ajout.
        try FeeKeyVault.shared.save(seed: Data(repeating: 0x09, count: 32), credential: Data(), for: account)
        defer { FeeKeyVault.shared.forget(account) }
        let here = SoftwarePasskeys()
        let original = here.signer()
        let chain = MockPasskeyChangeService(passkeys: [original])
        let session = AppSession(store: InMemoryLocalWalletStore(), config: config)
        let add = {
            PasskeyChangeModel(mode: .add, account: account, session: session, signer: MockChipSigner(), authenticator: here, service: chain)
        }

        // La passkey est créée et notée ; la personne s'arrête à la revue.
        await add().start()
        let made = try #require(session.passkeyToAdd)
        #expect(here.signedWith.isEmpty)
        // Rouvert plus tard : la passkey notée signe ici avec sa clé, elle est reprise telle quelle.
        await add().start()
        #expect(session.passkeyToAdd == made)
        #expect(here.signedWith == [made.publicKey])

        // Le fichier changé : la clé notée est celle de quelqu'un d'autre. Refusée ; une nouvelle passkey est créée.
        let stranger = P256.Signing.PrivateKey().publicKey.x963Representation
        try session.savePasskeyToAdd(PasskeyToAdd(account: account, credentialID: made.credentialID, publicKey: stranger, paysFees: true))
        await add().start()
        let fresh = try #require(session.passkeyToAdd)
        #expect(fresh.publicKey != stranger && fresh.publicKey != made.publicKey)

        // Une passkey notée qui n'est pas sur ce téléphone : oubliée de même.
        try session.savePasskeyToAdd(PasskeyToAdd(account: account, credentialID: Data(repeating: 0x0c, count: 16), publicKey: stranger))
        let model = add()
        await model.start()
        let last = try #require(session.passkeyToAdd)
        #expect(last.publicKey != stranger && last.publicKey != fresh.publicKey)

        // Approuvé par la passkey d'origine : le Main liste la nouvelle passkey, jamais la clé du fichier.
        await model.signWithPasskey()
        #expect(model.screen == .done, "\(model.phase)")
        #expect(try await chain.passkeys(of: account).map(\.publicKey) == [original.publicKey, last.publicKey])
    }
}
