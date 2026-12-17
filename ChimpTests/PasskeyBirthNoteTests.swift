import Foundation
import Testing
@testable import ChimpDAO

/// Étape 3 : la note de reprise et les deux refus qui l'entourent (CLIENT-INTEGRATION §5.8).
///
/// Ce qui est vérifié ici est tout ce qui ne demande ni réseau ni passkey : la décision de reprise,
/// la décision sur le code de naissance, et le fait que la note survive à un redémarrage sans casser
/// un fichier écrit avant qu'elle existe. Le déploiement lui-même se vérifie sur testnet.
struct PasskeyBirthNoteTests {
    /// Un code de compte quelconque, celui que l'app voudrait faire naître.
    static let build = "6907d84f6499c168da9f5c52d5bcbde644f1796e168bf14c294ebc6c1412f5a4"

    private let feePayer = ChimpNetworkConfig.testnet.legacyDeployer
    private let account = "CBNA3SRUIGWIQNXLL644Y7UYGG6RMZWIDBKRSDBMWVKR53SFGK626Y6I"

    private func note(account: String? = nil, feePayer: String? = nil) -> PasskeyBirthNote {
        PasskeyBirthNote(
            salt: Data(repeating: 0x5a, count: 32),
            account: account ?? self.account,
            credentialID: PasskeyCoreTests.credentialID,
            publicKey: PasskeyCoreTests.key,
            feePayer: feePayer ?? self.feePayer
        )
    }

    // MARK: La reprise

    /// Même compte de frais, même adresse prédite : la reprise est sûre. Sinon on refuse, on ne devine pas : un autre
    /// compte de frais ou un sel qui ne prédit plus l’adresse notée enverrait le compte ailleurs que là où la passkey le
    /// cherche.
    @Test("Une note se reprend avec le même compte de frais et la même adresse prédite ; sinon refus, sans déployer")
    func aNoteResumesOnlyOnTheSameFeeAccountAndAddress() throws {
        try PasskeyAccountBirth.checkResumable(note(), feePayer: feePayer, predicted: account)

        let otherFee = "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAWHF"
        #expect(throws: PasskeyBirthError.feePayerChanged(noted: otherFee, now: feePayer)) {
            try PasskeyAccountBirth.checkResumable(note(feePayer: otherFee), feePayer: feePayer, predicted: account)
        }
        let predicted = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"
        #expect(throws: PasskeyBirthError.addressMismatch(noted: account, predicted: predicted)) {
            try PasskeyAccountBirth.checkResumable(note(), feePayer: feePayer, predicted: predicted)
        }
    }

    // MARK: Le code de naissance

    private func fleet(head: String?, history: [String] = []) -> Fleet {
        Fleet(
            epoch: 1,
            pocket: FleetTarget(head: nil, history: []),
            account: FleetTarget(head: head, history: history)
        )
    }

    /// Le code du build doit être connu de la flotte (sa tête, ou une version qu'elle a remplacée mais garde en
    /// historique : le compte pourra être mis à jour) ; inconnu, un compte né là ne pourrait jamais l'être. Sans tête
    /// publiée, la flotte n'a pas d'avis (§5.8). La naissance se fait sur la **tête**, jamais sur une version remplacée.
    @Test("Naissance : le code du build est la tête ou l'historique de la flotte, jamais un code que personne n'a publié ; elle se fait sur la tête")
    func birthOnTheFleetHead() throws {
        let hash = Self.build
        try PasskeyAccountBirth.checkWasmRecognised(fleet: fleet(head: hash), hash: hash)
        try PasskeyAccountBirth.checkWasmRecognised(fleet: fleet(head: "ff00", history: [hash]), hash: hash)
        try PasskeyAccountBirth.checkWasmRecognised(fleet: fleet(head: nil), hash: hash)
        #expect(throws: PasskeyBirthError.self) {
            try PasskeyAccountBirth.checkWasmRecognised(fleet: fleet(head: "ff00", history: ["ee11"]), hash: hash)
        }

        #expect(try PasskeyAccountBirth.birthWasmHash(fleet: fleet(head: "4f2906b5", history: [hash])) == "4f2906b5")
        #expect(throws: PasskeyBirthError.noAccountHead) {
            try PasskeyAccountBirth.birthWasmHash(fleet: fleet(head: nil))
        }
    }

    // MARK: Ce que le téléphone garde

    /// La note survit à un redémarrage, et ne contient que du public.
    @Test func theNoteSurvivesARestart() throws {
        var wallet = LocalWallet()
        wallet.passkeyBirth = note()
        let data = try FileLocalWalletStore.encoder.encode(wallet)
        let back = try JSONDecoder().decode(LocalWallet.self, from: data)
        #expect(back.passkeyBirth == note())

        // Rien de secret : les seuls champs sont des faits publics de la chaîne.
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.lowercased().contains("private"))
        #expect(!text.contains("\"seed\""))
    }

    /// Un fichier sans création en cours ne porte pas le champ du tout, et se relit sans erreur :
    /// c'est ce qui fait qu'un fichier écrit avant ce champ reste lisible.
    @Test func aFileWithoutTheNoteStillReads() throws {
        let data = try FileLocalWalletStore.encoder.encode(LocalWallet())
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("passkeyBirth"), "Un champ absent, pas un champ nul")
        let wallet = try JSONDecoder().decode(LocalWallet.self, from: data)
        #expect(wallet.passkeyBirth == nil)
    }

    /// La note reconstruit le signataire avec le `rp_id_hash` du domaine, pas un autre.
    @Test func theNoteRebuildsTheSignerWithOurDomain() {
        let signer = note().signer
        #expect(signer.relyingPartyIDHash == PasskeyCoreTests.relyingPartyIDHash)
        #expect(signer.publicKey == PasskeyCoreTests.key)
        #expect(signer.credentialID == PasskeyCoreTests.credentialID)
    }
}
