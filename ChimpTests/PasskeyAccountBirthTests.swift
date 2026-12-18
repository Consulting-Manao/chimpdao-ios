import CryptoKit
import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Naissance d'un compte sans carte : les arguments du constructeur à trois arguments et l'adresse
/// prévue (CLIENT-INTEGRATION §5.8). Tout est hors ligne — ce qui demande le testnet (le déploiement
/// lui-même, puis `has_passkey`) viendra quand les trois blocages de `docs/passkeys/` seront levés.
///
/// Le point n°2 de la liste de conformité de §4 est ici : « construire une liste d'arguments de
/// constructeur égale à `TERMINAL_VEC_PASSKEYS` pour la passkey du vecteur ».
struct PasskeyAccountBirthTests {
    private let factory = ChimpNetworkConfig.testnet.contracts.factory
    private let feePayer = ChimpNetworkConfig.testnet.legacyDeployer
    private let wasmHash = "6907d84f6499c168da9f5c52d5bcbde644f1796e168bf14c294ebc6c1412f5a4"

    private var signer: PasskeySigner {
        PasskeySigner(
            publicKey: PasskeyCoreTests.key,
            credentialID: PasskeyCoreTests.credentialID,
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
    }

    private func base64<T: XDREncodable>(_ value: T) throws -> String {
        Data(try XDREncoder.encode(value)).base64EncodedString()
    }

    // MARK: Les arguments du constructeur

    @Test func thePasskeySetMatchesThePinnedVector() throws {
        let arguments = try ChimpAccountClient.constructorArguments(passkeys: [signer], factory: factory)
        #expect(arguments.count == 3)
        #expect(try base64(arguments[1]) == PasskeyCoreTests.vecPasskeys)
    }

    // MARK: Ce que le contrat refuserait, refusé avant d'envoyer

    /// `NoSigners` (`#505`), `TooManyPasskeys` (`#509`, `MAX_PASSKEYS`), `DuplicatePasskey` (`#508`) : ni la même clé, ni le
    /// même `credential_id`, deux fois ; puis une fabrique qui n'est pas un contrat et un sel qui n'a pas 32 octets.
    @Test("Ce que le contrat refuserait est refusé avant d'envoyer : aucun signataire, trop de passkeys, doublons, fabrique, sel")
    func whatTheContractWouldRefuseIsRefusedFirst() throws {
        #expect(throws: PasskeyError.self, "aucun signataire") {
            try ChimpAccountClient.constructorArguments(passkeys: [], factory: factory)
        }

        let many = (0...PasskeyWebAuthn.maxPasskeys).map { index in
            PasskeySigner(
                publicKey: Data([0x04]) + Data(repeating: UInt8(index + 1), count: 64),
                credentialID: Data(repeating: UInt8(index + 1), count: 16),
                relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
            )
        }
        #expect(throws: PasskeyError.self, "une passkey de trop") {
            try ChimpAccountClient.constructorArguments(passkeys: many, factory: factory)
        }
        let full = try ChimpAccountClient.constructorArguments(passkeys: Array(many.prefix(PasskeyWebAuthn.maxPasskeys)), factory: factory)
        guard case .vec(let listed) = full[1] else {
            Issue.record("the second argument is not a vector")
            return
        }
        #expect(listed?.count == PasskeyWebAuthn.maxPasskeys, "Le plafond lui-même est permis, toutes listées")

        let sameKey = PasskeySigner(
            publicKey: PasskeyCoreTests.key, credentialID: Data(repeating: 0x55, count: 16),
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
        #expect(throws: PasskeyError.self, "même clé") {
            try ChimpAccountClient.constructorArguments(passkeys: [signer, sameKey], factory: factory)
        }
        let sameCredential = PasskeySigner(
            publicKey: Data([0x04]) + Data(repeating: 0x22, count: 64), credentialID: PasskeyCoreTests.credentialID,
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
        #expect(throws: PasskeyError.self, "même credential id") {
            try ChimpAccountClient.constructorArguments(passkeys: [signer, sameCredential], factory: factory)
        }

        #expect(throws: PasskeyError.self, "fabrique qui n'est pas un contrat") {
            try ChimpAccountClient.constructorArguments(passkeys: [signer], factory: feePayer)
        }
        #expect(throws: PasskeyError.self, "sel de 31 octets") {
            try ChimpAccountClient.deployOperation(
                wasmHash: wasmHash, deployer: feePayer, passkeys: [signer], factory: factory,
                salt: Data(repeating: 0x5a, count: 31)
            )
        }
    }

    // MARK: L'adresse prévue

    /// L'adresse ne dépend que du payeur de frais et du sel : le même sel redonne la même adresse,
    /// c'est ce qui rend la création reprenable après une coupure (§5.8).
    @Test func theAddressIsAPureFunctionOfTheSalt() throws {
        let salt = Data(repeating: 0x5a, count: 32)
        let once = try ChimpAccountClient.predictedAddress(deployer: feePayer, salt: salt, network: .testnet)
        let twice = try ChimpAccountClient.predictedAddress(deployer: feePayer, salt: salt, network: .testnet)
        #expect(once == twice)
        #expect(once.hasPrefix("C"))

        let other = try ChimpAccountClient.predictedAddress(
            deployer: feePayer, salt: Data(repeating: 0x5b, count: 32), network: .testnet
        )
        #expect(once != other)
    }

    /// Un déploiement se construit bien : `createContractV2` (le constructeur à arguments), avec le sel
    /// qu'on lui donne et les trois arguments attendus.
    @Test func theDeployOperationCreatesAContractWithItsConstructor() throws {
        let salt = Data(repeating: 0x5a, count: 32)
        let operation = try ChimpAccountClient.deployOperation(
            wasmHash: wasmHash, deployer: feePayer, passkeys: [signer], factory: factory, salt: salt
        )
        guard case .createContractV2(let args) = operation.hostFunction else {
            Issue.record("the host function is not createContractV2")
            return
        }
        #expect(args.constructorArgs.count == 3)
        #expect(try base64(args.constructorArgs[1]) == PasskeyCoreTests.vecPasskeys)
        guard case .fromAddress(let fromAddress) = args.contractIDPreimage else {
            Issue.record("the contract id preimage is not fromAddress")
            return
        }
        #expect(fromAddress.salt.wrapped == salt)
    }

    // MARK: La reprise

    /// Une note se reprend sans nouvelle passkey, sur ce téléphone (trousseau) ou avec sa passkey seule (une sauvegarde
    /// restaurée ailleurs). Revue de sécurité H4-c : la note vit dans le fichier du portefeuille, qu'une sauvegarde
    /// restaure ; une clé que son compte de frais n'a pas signée ne naît jamais signataire. Une note qui ne se reprendra
    /// pas (clé non signée, passkey sans sortie PRF) ne bloque pas la création pour toujours : elle est oubliée, et l'essai
    /// suivant crée une nouvelle passkey, comme l'erreur le dit. Sous un autre `user.id` : au même, elle remplacerait la
    /// première, et les XLM de son compte de frais ne se rendraient plus par elle.
    @MainActor
    @Test("Une note se reprend intacte (trousseau ou passkey seule) ; une clé remplacée, une note non signée ou une passkey sans sortie PRF : oubliée, et l'essai suivant crée une nouvelle passkey sans remplacer la première")
    func aNoteResumesOnlyAsItsFeeAccountSignedIt() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let prf = Data(repeating: 0x07, count: 32)
        let authenticator = MockPasskeyAuthenticator(
            registration: .success(PasskeyAttestation.Registration(
                publicKey: PasskeyCoreTests.key, credentialID: PasskeyCoreTests.credentialID,
                relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash(), prfOutput: prf
            )),
            assertion: .success(PasskeyAssertion(
                credentialID: PasskeyCoreTests.credentialID, authenticatorData: Data(), clientDataJSON: Data(), signature: Data(),
                userHandle: nil, prfOutput: prf
            ))
        )
        var stored: PasskeyBirthNote?
        let birth = PasskeyAccountBirth(
            accounts: ChimpAccountClient(client: client, config: config), client: client, config: config,
            authenticator: authenticator, fleetReader: ChainFleetReader(client),
            readNote: { stored }, writeNote: { stored = $0 }
        )
        let (note, fee, _) = try await birth.feePasskey()
        defer { FeeKeyVault.shared.forget(note.account) }
        #expect(try await birth.feePasskey().resumed)
        FeeKeyVault.shared.forget(note.account)
        let (_, again, resumed) = try await birth.feePasskey()
        #expect(resumed && again.address == fee.address && authenticator.createdCount == 1)

        // La clé d'un autre, par l'une et l'autre voie (la seconde garde la graine au trousseau), puis une note d'avant la
        // signature.
        var altered = note
        altered.publicKey = P256.Signing.PrivateKey().publicKey.x963Representation
        var unsigned = note
        unsigned.binding = nil
        for (written, keychain) in [(altered, true), (altered, false), (unsigned, true)] {
            if !keychain { FeeKeyVault.shared.forget(note.account) }
            stored = written
            await #expect(throws: PasskeyBirthError.noteNotSigned) { try await birth.feePasskey() }
            #expect(stored == nil)
        }

        FeeKeyVault.shared.forget(note.account)
        stored = note
        authenticator.assertionResult = .success(PasskeyAssertion(
            credentialID: PasskeyCoreTests.credentialID, authenticatorData: Data(), clientDataJSON: Data(), signature: Data(), userHandle: nil
        ))
        await #expect(throws: FeeAccountError.noPRF) { try await birth.feePasskey() }
        #expect(stored == nil)
        let (fresh, _, created) = try await birth.feePasskey()
        defer { FeeKeyVault.shared.forget(fresh.account) }
        #expect(!created && authenticator.createdCount == 2 && stored == fresh)
        #expect(authenticator.lastUserHandle == fresh.salt && fresh.salt != note.salt)
    }

    /// Une naissance avec carte vérifie le code avant la passkey : quand la chaîne nomme une autre tête que celle livrée
    /// avec l'app, rien n'est créé, noté ni financé, au lieu d'un refus après le PIN et le tap.
    @MainActor
    @Test("Naissance avec carte sur une chaîne qui a changé de tête depuis l'app : refusée avant la passkey et le compte de frais")
    func aCardBirthChecksTheCodeBeforeThePasskey() async {
        struct NewerHead: FleetReading {
            func view() async throws -> FleetView {
                let head = String(repeating: "66", count: 32)
                return FleetView(epoch: 2, pocket: nil, account: head, pocketHistory: [], accountHistory: [head])
            }
        }
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        var stored: PasskeyBirthNote?
        let authenticator = MockPasskeyAuthenticator()
        let birth = PasskeyAccountBirth(
            accounts: ChimpAccountClient(client: client, config: config), client: client, config: config,
            authenticator: authenticator, fleetReader: NewerHead(),
            readNote: { stored }, writeNote: { stored = $0 }
        )
        await #expect(throws: PasskeyBirthError.wasmNotRecognised(config.contracts.accountCode.head)) {
            try await birth.cardBirthFees()
        }
        #expect(authenticator.createdCount == 0 && stored == nil)
    }
}
