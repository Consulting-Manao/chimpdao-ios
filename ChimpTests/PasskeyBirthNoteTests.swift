import Foundation
import Testing
@testable import ChimpDAO

/// Étape 3 : la note de reprise et les deux refus qui l'entourent (CLIENT-INTEGRATION §5.8).
///
/// Ce qui est vérifié ici est tout ce qui ne demande ni réseau ni passkey : la décision de reprise,
/// la décision sur le code de naissance, et le fait que la note survive à un redémarrage sans casser
/// un fichier écrit avant qu'elle existe. Le déploiement lui-même se vérifie sur testnet.
struct PasskeyBirthNoteTests {
    private let feePayer = ChimpNetworkConfig.testnet.feePayer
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

    /// Même compte de frais, même adresse prédite : la reprise est sûre.
    @Test func aNoteFromTheSameFeeAccountResumes() throws {
        try PasskeyAccountBirth.checkResumable(note(), feePayer: feePayer, predicted: account)
    }

    /// Le compte de frais a changé : l'adresse serait différente, donc redéployer enverrait le compte
    /// ailleurs que là où la passkey le cherche. On refuse, on ne devine pas.
    @Test func aNoteFromAnotherFeeAccountIsRefused() throws {
        let error = #expect(throws: PasskeyBirthError.self) {
            try PasskeyAccountBirth.checkResumable(
                note(feePayer: "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAWHF"),
                feePayer: feePayer,
                predicted: account
            )
        }
        #expect(error?.errorDescription?.contains("can no longer be created from this device") == true)
    }

    /// Le sel ne prédit plus l'adresse écrite dans la note : refus, sans déployer.
    @Test func aNoteWhoseAddressNoLongerMatchesIsRefused() throws {
        #expect(throws: PasskeyBirthError.self) {
            try PasskeyAccountBirth.checkResumable(
                note(),
                feePayer: feePayer,
                predicted: "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"
            )
        }
    }

    /// Chaque refus a un texte qu'une personne peut lire : aucun n'est un code nu.
    @Test func everyRefusalIsWorded() {
        let errors: [PasskeyBirthError] = [
            .feePayerChanged(noted: "G1", now: "G2"),
            .addressMismatch(noted: "C1", predicted: "C2"),
            .wasmNotRecognised("abcd"),
            .passkeyNotOnChain(account: "C1"),
        ]
        for error in errors {
            #expect(error.errorDescription?.isEmpty == false)
        }
    }

    // MARK: Le code de naissance

    private func fleet(head: String?, history: [String] = []) -> Fleet {
        Fleet(
            epoch: 1,
            pocket: FleetTarget(head: nil, history: [], legacy: false),
            account: FleetTarget(head: head, history: history, legacy: false)
        )
    }

    /// Le code du build est la tête de la flotte : on peut faire naître.
    @Test func birthOnTheFleetHeadIsAllowed() throws {
        let hash = ChimpNetworkConfig.testnet.contracts.accountWasmHash
        try PasskeyAccountBirth.checkWasmRecognised(fleet: fleet(head: hash), hash: hash)
    }

    /// Le code du build est une version que la flotte a remplacée mais garde en historique : permis
    /// aussi, le compte pourra être mis à jour.
    @Test func birthOnAHashInTheHistoryIsAllowed() throws {
        let hash = ChimpNetworkConfig.testnet.contracts.accountWasmHash
        try PasskeyAccountBirth.checkWasmRecognised(fleet: fleet(head: "ff00", history: [hash]), hash: hash)
    }

    /// Code inconnu de la flotte : refus. Un compte né là ne pourrait jamais être mis à jour.
    @Test func birthOnCodeNobodyPublishedIsRefused() throws {
        #expect(throws: PasskeyBirthError.self) {
            try PasskeyAccountBirth.checkWasmRecognised(
                fleet: fleet(head: "ff00", history: ["ee11"]),
                hash: ChimpNetworkConfig.testnet.contracts.accountWasmHash
            )
        }
    }

    /// Aucune tête publiée : la flotte n'a pas d'avis, le choix du build tient (§5.8).
    @Test func birthIsAllowedWhenTheFleetPinsNothing() throws {
        let hash = ChimpNetworkConfig.testnet.contracts.accountWasmHash
        try PasskeyAccountBirth.checkWasmRecognised(fleet: fleet(head: nil), hash: hash)
    }

    // MARK: Sur quel code le compte naît

    /// La naissance se fait sur la **tête** de la flotte, jamais sur le hash livré avec l'app : ce
    /// dernier est le premier wasm du compte, dont le constructeur ne prend que des cartes. L'appeler
    /// avec trois arguments donne `Error(Context, InvalidAction)` dès la simulation — c'est l'erreur
    /// relevée sur testnet le 2026-12-05.
    @Test func theBirthUsesTheFleetHeadAndNotTheBundledHash() throws {
        let bundled = ChimpNetworkConfig.testnet.contracts.accountWasmHash
        let head = "4f2906b5"
        let chosen = try PasskeyAccountBirth.birthWasmHash(fleet: fleet(head: head, history: [bundled]))
        #expect(chosen == head)
        #expect(chosen != bundled)
    }

    /// Aucune tête publiée : `readFleet` retombe sur le hash livré, marqué `legacy`. Il n'y a alors
    /// aucun code connu qui gère les passkeys, donc on refuse au lieu de faire naître un compte qui
    /// « trapperait ».
    @Test func noAccountHeadMeansNoPasskeyBirth() throws {
        let bundled = ChimpNetworkConfig.testnet.contracts.accountWasmHash
        let legacy = Fleet(
            epoch: nil,
            pocket: FleetTarget(head: nil, history: [], legacy: true),
            account: FleetTarget(head: bundled, history: [], legacy: true)
        )
        #expect(throws: PasskeyBirthError.noAccountHead) {
            try PasskeyAccountBirth.birthWasmHash(fleet: legacy)
        }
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
