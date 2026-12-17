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

    /// Un compte né d'une passkey n'a **aucune** carte : le premier argument est un vecteur vide.
    @Test func theCardSetIsEmpty() throws {
        let arguments = try ChimpAccountClient.constructorArguments(passkeys: [signer], factory: factory)
        guard case .vec(let cards) = arguments[0] else {
            Issue.record("the first argument is not a vector")
            return
        }
        #expect(cards?.isEmpty == true)
    }

    /// Le troisième argument est la fabrique du réseau, prise dans la configuration et nulle part ailleurs.
    @Test func theFactoryComesFromTheConfiguration() throws {
        let arguments = try ChimpAccountClient.constructorArguments(passkeys: [signer], factory: factory)
        #expect(try base64(arguments[2]) == base64(SCValXDR.address(try SCAddressXDR(contractId: factory))))
    }

    @Test func severalPasskeysAreAllListed() throws {
        let second = PasskeySigner(
            publicKey: Data([0x04]) + Data(repeating: 0x11, count: 64),
            credentialID: Data(repeating: 0x44, count: 20),
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
        let arguments = try ChimpAccountClient.constructorArguments(passkeys: [signer, second], factory: factory)
        guard case .vec(let passkeys) = arguments[1] else {
            Issue.record("the second argument is not a vector")
            return
        }
        #expect(passkeys?.count == 2)
    }

    // MARK: Ce que le contrat refuserait, refusé avant d'envoyer

    /// `NoSigners` (`#505`) : le constructeur exige au moins un signataire.
    @Test func anAccountWithNoSignerIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try ChimpAccountClient.constructorArguments(passkeys: [], factory: factory)
        }
    }

    /// `TooManyPasskeys` (`#509`) : `MAX_PASSKEYS` du contrat.
    @Test func morePasskeysThanTheAccountHoldsAreRefused() throws {
        let many = (0...PasskeyWebAuthn.maxPasskeys).map { index in
            PasskeySigner(
                publicKey: Data([0x04]) + Data(repeating: UInt8(index + 1), count: 64),
                credentialID: Data(repeating: UInt8(index + 1), count: 16),
                relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
            )
        }
        #expect(throws: PasskeyError.self) {
            try ChimpAccountClient.constructorArguments(passkeys: many, factory: factory)
        }
        #expect(throws: Never.self) {
            try ChimpAccountClient.constructorArguments(passkeys: Array(many.prefix(PasskeyWebAuthn.maxPasskeys)), factory: factory)
        }
    }

    /// `DuplicatePasskey` (`#508`) : ni la même clé, ni le même `credential_id`, deux fois.
    @Test func aDuplicateKeyOrCredentialIDIsRefused() throws {
        let sameKey = PasskeySigner(
            publicKey: PasskeyCoreTests.key,
            credentialID: Data(repeating: 0x55, count: 16),
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
        #expect(throws: PasskeyError.self) {
            try ChimpAccountClient.constructorArguments(passkeys: [signer, sameKey], factory: factory)
        }
        let sameCredential = PasskeySigner(
            publicKey: Data([0x04]) + Data(repeating: 0x22, count: 64),
            credentialID: PasskeyCoreTests.credentialID,
            relyingPartyIDHash: PasskeyCoreTests.relyingPartyIDHash
        )
        #expect(throws: PasskeyError.self) {
            try ChimpAccountClient.constructorArguments(passkeys: [signer, sameCredential], factory: factory)
        }
    }

    @Test func aFactoryThatIsNotAContractIsRefused() throws {
        #expect(throws: PasskeyError.self) {
            try ChimpAccountClient.constructorArguments(passkeys: [signer], factory: feePayer)
        }
    }

    @Test func aSaltOfTheWrongLengthIsRefused() throws {
        #expect(throws: PasskeyError.self) {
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

    /// La poignée de la passkey porte l'adresse prévue : une reconnexion lit le compte dedans, sans
    /// rien recalculer, et sans que rien de local ne fasse foi.
    @Test func theUserHandleCarriesThePredictedAccount() throws {
        let salt = Data(repeating: 0x5a, count: 32)
        let account = try ChimpAccountClient.predictedAddress(deployer: feePayer, salt: salt, network: .testnet)
        let handle = try PasskeyWebAuthn.userHandle(salt: salt, account: account)
        #expect(try PasskeyWebAuthn.account(ofUserHandle: handle) == account)
        #expect(try PasskeyWebAuthn.decodeUserHandle(handle).salt == salt)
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

    // MARK: Une reprise impossible

    /// Une note que sa passkey ne peut plus reprendre (aucune sortie PRF) ne bloque pas la création pour toujours : elle
    /// est oubliée, et l'essai suivant crée une nouvelle passkey, comme l'erreur le dit.
    @MainActor
    @Test func aNoteItsPasskeyCannotResumeGivesWayToANewPasskey() async throws {
        let config = ChimpNetworkConfig.testnet
        let client = SorobanClient(config: config)
        let salt = SorobanAuth.randomBytes(count: 32)
        var stored: PasskeyBirthNote? = PasskeyBirthNote(
            salt: salt, account: try ChimpAccountClient.predictedAddress(deployer: feePayer, salt: salt, network: .testnet),
            credentialID: PasskeyCoreTests.credentialID, publicKey: PasskeyCoreTests.key, feePayer: feePayer
        )
        let authenticator = MockPasskeyAuthenticator(
            registration: .success(PasskeyAttestation.Registration(
                publicKey: PasskeyCoreTests.key, credentialID: Data(repeating: 0x33, count: 16),
                relyingPartyIDHash: PasskeyWebAuthn.relyingPartyIDHash(), prfOutput: Data(repeating: 0x07, count: 32)
            )),
            assertion: .success(PasskeyAssertion(
                credentialID: PasskeyCoreTests.credentialID, authenticatorData: Data(), clientDataJSON: Data(), signature: Data(), userHandle: nil
            ))
        )
        let birth = PasskeyAccountBirth(
            accounts: ChimpAccountClient(client: client, config: config), client: client, config: config,
            authenticator: authenticator, fleetReader: ChainFleetReader(client),
            readNote: { stored }, writeNote: { stored = $0 }
        )
        await #expect(throws: FeeAccountError.noPRF) { try await birth.feePasskey(salt: nil) }
        #expect(stored == nil)
        let (note, _, resumed) = try await birth.feePasskey(salt: nil)
        defer { FeeKeyVault.shared.forget(note.account) }
        #expect(!resumed && authenticator.createdCount == 1 && stored == note)
    }
}
