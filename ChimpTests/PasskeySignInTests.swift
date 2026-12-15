import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Étape 4, le cœur : la connexion découvrable (CLIENT-INTEGRATION §5.9) et la lecture de
/// `passkeys()`. Ce qui demande la feuille du système et la chaîne se vérifie sur l'appareil ; ici,
/// tout ce qui décide.
struct PasskeySignInTests {
    private let account = "CBQLAV2TUVCGRT4ECUIJVAKSP6VHLUGTJRK6RE3M3PXALJ5VTLP25VKA"

    // MARK: La poignée nomme le compte, et rien d'autre ne le dit

    /// Les deux poignées : `salt ‖ compte` (passkey ajoutée à un compte qui existe) nomme son compte ; le sel seul
    /// (naissance) le fait nommer par le compte de frais que la passkey dérive, et sans sortie PRF rien n'est deviné.
    @Test func bothHandlesNameTheirAccount() throws {
        let salt = Data(repeating: 0x5a, count: 32)
        let handle = try PasskeyWebAuthn.userHandle(salt: salt, account: account)
        #expect(try PasskeySignIn.account(ofUserHandle: handle, feeAccount: nil, network: .testnet) == account)
        let fee = "GCCEZQBG5KTHWXPU3FJWHWISNIUHENXKXZKY4QMVA4BL3ZRLGIBPLRFY"
        #expect(try PasskeySignIn.account(ofUserHandle: salt, feeAccount: fee, network: .testnet)
            == ChimpAccountClient.predictedAddress(deployer: fee, salt: salt, network: .testnet))
        #expect(throws: FeeAccountError.noPRF) { try PasskeySignIn.account(ofUserHandle: salt, feeAccount: nil, network: .testnet) }
    }

    /// Une passkey d'une autre app, ou sans poignée : on ne devine pas le compte.
    @Test(arguments: [0, 31, 63, 65, 128]) func aHandleOfAnotherShapeIsRefused(length: Int) {
        #expect(throws: PasskeySignInError.notOurPasskey) {
            try PasskeySignIn.account(ofUserHandle: length == 0 ? nil : Data(repeating: 0x11, count: length), feeAccount: nil, network: .testnet)
        }
    }

    /// Chaque refus se formule pour une personne.
    @Test func everyRefusalIsWorded() {
        let errors: [PasskeySignInError] = [.notOurPasskey, .handleNamesNoAccount, .notOnThatAccount(account: account)]
        for error in errors { #expect(error.errorDescription?.isEmpty == false) }
    }

    // MARK: Lire `passkeys()`

    private func scPasskey(credentialID: Data, key: Data, rpIDHash: Data) throws -> SCValXDR {
        try ChipAuthEncoding.passkeySigner(publicKey: key, credentialID: credentialID, relyingPartyIDHash: rpIDHash)
    }

    /// Le décodage est l'inverse exact de l'encodage épinglé : on réencode le vecteur du §4 et on le
    /// relit.
    @Test func passkeysDecodeBackToWhatWasEncoded() throws {
        let encoded = SCValXDR.vec([
            try scPasskey(
                credentialID: PasskeyCoreTests.credentialID,
                key: PasskeyCoreTests.key,
                rpIDHash: PasskeyCoreTests.relyingPartyIDHash
            )
        ])
        let decoded = try ChimpAccountClient.decodePasskeys(encoded)
        #expect(decoded.count == 1)
        #expect(decoded[0].publicKey == PasskeyCoreTests.key)
        #expect(decoded[0].credentialID == PasskeyCoreTests.credentialID)
        #expect(decoded[0].relyingPartyIDHash == PasskeyCoreTests.relyingPartyIDHash)
    }

    @Test func anEmptyPasskeyListDecodes() throws {
        #expect(try ChimpAccountClient.decodePasskeys(.vec([])).isEmpty)
    }

    /// Une forme inattendue est une erreur, jamais une liste raccourcie : une passkey qu'on n'aurait
    /// pas su lire ferait refuser à tort une connexion légitime.
    @Test func amalformedPasskeyIsAnErrorNotASkippedEntry() throws {
        #expect(throws: (any Error).self) { try ChimpAccountClient.decodePasskeys(.bool(true)) }
        #expect(throws: (any Error).self) { try ChimpAccountClient.decodePasskeys(.vec([.bool(true)])) }
        // Une entrée à qui il manque `rp_id_hash`.
        let incomplete = ChipAuthEncoding.map([
            ("credential_id", .bytes(PasskeyCoreTests.credentialID)),
            ("key", .bytes(PasskeyCoreTests.key)),
        ])
        #expect(throws: (any Error).self) { try ChimpAccountClient.decodePasskeys(.vec([incomplete])) }
    }

    // MARK: La barrière réseau

    private func fleet(head: String?) -> Fleet {
        Fleet(epoch: 1, pocket: FleetTarget(head: nil, history: []), account: FleetTarget(head: head, history: []))
    }

    /// Une tête de compte publiée : on peut proposer la création par passkey.
    @Test func creationIsOfferedWhenTheFleetPublishesAHead() {
        #expect(PasskeyAvailability.canCreate(fleet: fleet(head: "8cbc34c0")))
    }

    /// Aucune tête : le lien reste caché, plutôt que montré puis refusé.
    @Test func creationIsNotOfferedWithoutAHead() {
        #expect(!PasskeyAvailability.canCreate(fleet: fleet(head: nil)))
    }

    // MARK: Ce que le téléphone retient d'une passkey

    /// Une passkey gardée localement n'est qu'un indice, et ne contient que du public.
    @Test func aSavedPasskeyHoldsOnlyPublicValues() throws {
        let signer = PasskeySigner(
            publicKey: PasskeyCoreTests.key,
            credentialID: PasskeyCoreTests.credentialID,
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
        let saved = SavedPasskey(signer, name: "iPhone de Léo")
        #expect(saved.credentialID == PasskeyCoreTests.credentialID.hexString)
        #expect(saved.publicKey == PasskeyCoreTests.key.hexString)
        #expect(saved.id == saved.credentialID)

        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: account, cards: [], passkeys: [saved])
        let data = try FileLocalWalletStore.encoder.encode(wallet)
        let back = try JSONDecoder().decode(LocalWallet.self, from: data)
        #expect(back.account?.passkeys == [saved])
        // Un compte sans carte est parfaitement valable.
        #expect(back.account?.cards.isEmpty == true)
    }

    /// Un compte enregistré avant ce champ reste lisible, et n'a simplement pas de passkey.
    @Test func anAccountSavedBeforeThisFieldStillReads() throws {
        let older = Data(#"{"address":"\#(account)","cards":[]}"#.utf8)
        let saved = try JSONDecoder().decode(SavedAccount.self, from: older)
        #expect(saved.passkeys == nil)
        #expect(saved.address == account)
    }
}
