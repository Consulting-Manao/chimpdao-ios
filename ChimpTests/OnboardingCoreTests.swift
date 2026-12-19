import CryptoKit
import Foundation
import P256K
import stellarsdk
import Synchronization
import Testing
@testable import ChimpDAO

/// Onboarding, étape 1 : briques de `Core/` (autorisations Soroban, `set_owner`, déploiement du Main account,
/// SAC, résolution « qui es-tu ? », preuve de possession).
/// Valeurs de référence calculées par les fonctions du terminal (`chip-auth.ts` : `authPayloadHash`, `restamp`,
/// `preSignedAuthEntries` ; `provisioning.ts` : `deployAccount`, `predictPocket` ; `sac.ts`), recopiées telles quelles
/// et exécutées avec `@stellar/stellar-sdk` 17.0.1 (version du `bun.lock` du terminal).
struct OnboardingCoreTests {
    private let k1Key = Fixture.infineonKey
    private let r1Key = Fixture.duoxKey
    private let config = ChimpNetworkConfig.testnet
    private let passphrase = ChimpNetworkConfig.testnet.passphrase
    private let signature = Data(hex: String(repeating: "11", count: 32) + String(repeating: "22", count: 32))!

    /// Valeurs du terminal.
    private let pocketK1 = "CALWOI2Z6NZ5ULEYRXZZTN7M35CMWMS6YJXTQTVPIOQXKEKWKTVELEMX"
    private let accountK1 = Fixture.otherAccount
    private let accountR1 = "CBNQ52VRIYPR5LSFTMVJOIGJYM4DKVUWUJUBNFX74IEZPYOUJFXQ26TA"
    private let positiveNonce: Int64 = 1_234_567_890_123_456_789

    // MARK: Autorisations Soroban (V1 et V2)

    @Test("Entrée set_owner déclarée (V1, signature void) : mêmes octets que preSignedAuthEntries, nonce positif et négatif ; nonce aléatoire lu comme getBigInt64(0, false)")
    func declaredEntryBytes() throws {
        #expect(try base64(setOwnerEntry(nonce: positiveNonce))
            == "AAAAAQAAAAEXZyNZ83PaLJiN85m37N9EyzJewm84Tq9DoXURVlTqRREiEPR96YEVAAAD6AAAAAEAAAAAAAAAARdnI1nzc9osmI3zmbfs30TLMl7CbzhOr0OhdRFWVOpFAAAACXNldF9vd25lcgAAAAAAAAEAAAASAAAAAenOg8rVpsXEdCQ/K5nUQJNY2kvIsPXYP7eLWCx/W9saAAAAAA==")
        #expect(try base64(setOwnerEntry(nonce: -42))
            == "AAAAAQAAAAEXZyNZ83PaLJiN85m37N9EyzJewm84Tq9DoXURVlTqRf/////////WAAAD6AAAAAEAAAAAAAAAARdnI1nzc9osmI3zmbfs30TLMl7CbzhOr0OhdRFWVOpFAAAACXNldF9vd25lcgAAAAAAAAEAAAASAAAAAenOg8rVpsXEdCQ/K5nUQJNY2kvIsPXYP7eLWCx/W9saAAAAAA==")
        #expect(SorobanAuth.int64(bigEndian: [UInt8](Data(hex: "ffffffffffffffff")!)) == -1)
        #expect(SorobanAuth.int64(bigEndian: [UInt8](Data(hex: "0102030405060708")!)) == 72_623_859_790_382_856)
        #expect(SorobanAuth.int64(bigEndian: [UInt8](Data(hex: "8000000000000000")!)) == Int64.min)
    }

    @Test("Digest V1 (HashIdPreimageSorobanAuthorization) identique à authPayloadHash ; set_owner déclaré : expiration = ledger actuel + 120, même digest que le terminal, marge de 20 ledgers")
    func payloadHashV1() throws {
        #expect(try SorobanAuth.payloadHash(setOwnerEntry(nonce: positiveNonce), passphrase: passphrase, expirationLedger: 1000).hexString
            == "b0764b7ba9d659562488ee5efcf4c8e55c8c7e1a3cdfa5cb7756f982a2a1ef31")
        #expect(try SorobanAuth.payloadHash(setOwnerEntry(nonce: -42), passphrase: passphrase, expirationLedger: 1000).hexString
            == "9a59a83d900325d9a668f69b211db0b628d067e7477fed92e565958982f9c793")

        let declared = try PocketClient.declareSetOwner(
            pocket: pocketK1, newOwner: accountK1, passphrase: passphrase, currentLedger: 880, nonce: positiveNonce
        )
        #expect(declared.expirationLedger == 1000)
        #expect(declared.digest.hexString == "b0764b7ba9d659562488ee5efcf4c8e55c8c7e1a3cdfa5cb7756f982a2a1ef31")
        #expect(!declared.needsRefresh(currentLedger: 880))
        #expect(!declared.needsRefresh(currentLedger: 980))
        #expect(declared.needsRefresh(currentLedger: 981))
        #expect(declared.needsRefresh(currentLedger: 1200))
    }

    @Test("Une entrée V2 (Protocol 28) est hashée en V2 (…WithAddress), jamais convertie")
    func payloadHashV2() throws {
        let v2 = try asV2(setOwnerEntry(nonce: positiveNonce))
        #expect(try base64(v2)
            == "AAAAAgAAAAEXZyNZ83PaLJiN85m37N9EyzJewm84Tq9DoXURVlTqRREiEPR96YEVAAAD6AAAAAEAAAAAAAAAARdnI1nzc9osmI3zmbfs30TLMl7CbzhOr0OhdRFWVOpFAAAACXNldF9vd25lcgAAAAAAAAEAAAASAAAAAenOg8rVpsXEdCQ/K5nUQJNY2kvIsPXYP7eLWCx/W9saAAAAAA==")
        #expect(try SorobanAuth.payloadHash(v2, passphrase: passphrase, expirationLedger: 1000).hexString
            == "bab27f8da1fdaecfcb05db0512c4830108fd91b054006fafbc99b2d3610d9a75")
        #expect(try SorobanAuth.payloadHash(v2, passphrase: passphrase, expirationLedger: 1120).hexString
            == "19886a85ac7fb05678d3034964df0c899cc252a806ca12f0d70e04a3b725740a")
        #expect(try SorobanAuth.payloadHash(asV2(setOwnerEntry(nonce: -42)), passphrase: passphrase, expirationLedger: 1000).hexString
            == "a6455cbf8f12fefe90beecbcd6bc5f7c95419a1676d8fbcec1bc91c8064c307d")
        #expect(try SorobanAuth.payloadHash(asV2(setOwnerEntry(nonce: -42)), passphrase: passphrase, expirationLedger: 1120).hexString
            == "2c8ba05c296496c5999e1a10155d4109f184a90a0a2f8c81db4a0e2d14adbedf")
    }

    @Test("restamp : signature et expiration remplacées dans la variante reçue (V1 reste V1, V2 reste V2)")
    func restampKeepsVariant() throws {
        let auth = try ChipAuthEncoding.chipAuthSecp256k1(signature: signature, recoveryID: 1)
        let v1 = try SorobanAuth.restamped(setOwnerEntry(nonce: positiveNonce), signature: auth)
        #expect(try base64(v1)
            == "AAAAAQAAAAEXZyNZ83PaLJiN85m37N9EyzJewm84Tq9DoXURVlTqRREiEPR96YEVAAAD6AAAABAAAAABAAAAAgAAAA8AAAAJU2VjcDI1NmsxAAAAAAAAEQAAAAEAAAACAAAADwAAAAtyZWNvdmVyeV9pZAAAAAADAAAAAQAAAA8AAAAJc2lnbmF0dXJlAAAAAAAADQAAAEARERERERERERERERERERERERERERERERERERERERERESIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiAAAAAAAAAAEXZyNZ83PaLJiN85m37N9EyzJewm84Tq9DoXURVlTqRQAAAAlzZXRfb3duZXIAAAAAAAABAAAAEgAAAAHpzoPK1abFxHQkPyuZ1ECTWNpLyLD12D+3i1gsf1vbGgAAAAA=")
        let v2 = try SorobanAuth.restamped(asV2(setOwnerEntry(nonce: positiveNonce)), expirationLedger: 1120, signature: auth)
        #expect(SorobanAuth.isAddressV2(v2))
        #expect(try base64(v2)
            == "AAAAAgAAAAEXZyNZ83PaLJiN85m37N9EyzJewm84Tq9DoXURVlTqRREiEPR96YEVAAAEYAAAABAAAAABAAAAAgAAAA8AAAAJU2VjcDI1NmsxAAAAAAAAEQAAAAEAAAACAAAADwAAAAtyZWNvdmVyeV9pZAAAAAADAAAAAQAAAA8AAAAJc2lnbmF0dXJlAAAAAAAADQAAAEARERERERERERERERERERERERERERERERERERERERERESIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiAAAAAAAAAAEXZyNZ83PaLJiN85m37N9EyzJewm84Tq9DoXURVlTqRQAAAAlzZXRfb3duZXIAAAAAAAABAAAAEgAAAAHpzoPK1abFxHQkPyuZ1ECTWNpLyLD12D+3i1gsf1vbGgAAAAA=")
    }

    @Test("Credentials du compte source ou avec délégués : refusés, jamais signés")
    func nonAddressCredentials() throws {
        let entry = try setOwnerEntry(nonce: 1)
        let source = SorobanAuthorizationEntryXDR(credentials: .sourceAccount, rootInvocation: entry.rootInvocation)
        #expect(throws: SorobanAuth.AuthError.notAddressCredentials("source account")) {
            try SorobanAuth.payloadHash(source, passphrase: passphrase, expirationLedger: 1000)
        }
        #expect(throws: SorobanAuth.AuthError.self) { try SorobanAuth.restamped(source, signature: .void) }
    }

    @Test("Opération set_owner avec l'entrée signée : mêmes octets que invokeContractFunction du terminal")
    func setOwnerOperation() throws {
        let declared = try PocketClient.declareSetOwner(
            pocket: pocketK1, newOwner: accountK1, passphrase: passphrase, currentLedger: 880, nonce: positiveNonce
        )
        let entry = try declared.signed(with: try ChipAuthEncoding.chipAuthSecp256k1(signature: signature, recoveryID: 1))
        let client = SorobanClient(config: config)
        let source = try Account(accountId: config.legacyDeployer, sequenceNumber: 1234)
        let transaction = try PocketClient(client: client).setOwnerTransaction(source: source, pocket: pocketK1, newOwner: accountK1, signedEntry: entry)
        #expect(try base64(transaction.operations[0].toXDR())
            == "AAAAAAAAABgAAAAAAAAAARdnI1nzc9osmI3zmbfs30TLMl7CbzhOr0OhdRFWVOpFAAAACXNldF9vd25lcgAAAAAAAAEAAAASAAAAAenOg8rVpsXEdCQ/K5nUQJNY2kvIsPXYP7eLWCx/W9saAAAAAQAAAAEAAAABF2cjWfNz2iyYjfOZt+zfRMsyXsJvOE6vQ6F1EVZU6kURIhD0femBFQAAA+gAAAAQAAAAAQAAAAIAAAAPAAAACVNlY3AyNTZrMQAAAAAAABEAAAABAAAAAgAAAA8AAAALcmVjb3ZlcnlfaWQAAAAAAwAAAAEAAAAPAAAACXNpZ25hdHVyZQAAAAAAAA0AAABAEREREREREREREREREREREREREREREREREREREREREREiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIgAAAAAAAAABF2cjWfNz2iyYjfOZt+zfRMsyXsJvOE6vQ6F1EVZU6kUAAAAJc2V0X293bmVyAAAAAAAAAQAAABIAAAAB6c6DytWmxcR0JD8rmdRAk1jaS8iw9dg/t4tYLH9b2xoAAAAA")
        #expect(transaction.sourceAccount.keyPair.accountId == config.legacyDeployer)
    }

    // MARK: Main account

    @Test("Main account : adresse prévue (déployeur = payeur de frais, sel = sha256(clé)) identique à deployAccount ; le sel donné est celui de l'opération de déploiement")
    func predictedAccount() throws {
        #expect(try ChimpAccountClient.predictedAddress(deployer: config.legacyDeployer, publicKey: k1Key, network: .testnet) == accountK1)
        #expect(try ChimpAccountClient.predictedAddress(deployer: config.legacyDeployer, publicKey: r1Key, network: .testnet) == accountR1)
        // Les Mains des cartes déjà nées sur le mainnet dérivent leur adresse de ce payeur (le relayer du Worker,
        // `chimpdao-contracts/README.md`) : le changer les perdrait tous.
        #expect(ChimpNetworkConfig.mainnet.legacyDeployer == "GATMYDU4FEPGJUGFPAE4ADAWZPDUVLNSIX5A2QJ2JC67BNQV5LPGPCLW")
        #expect(try PocketFactoryClient.predictedPocket(factory: config.contracts.factory, publicKey: k1Key, network: .testnet) == pocketK1)

        let salt = Data(repeating: 0x5a, count: 32)
        let operation = try ChimpAccountClient.deployOperation(
            wasmHash: "6907d84f6499c168da9f5c52d5bcbde644f1796e168bf14c294ebc6c1412f5a4", deployer: config.legacyDeployer,
            card: ChipKeyInfo(kind: .infineon2Go, publicKey: k1Key, pinActive: true), passkeys: [], factory: config.contracts.factory, salt: salt
        )
        guard case .createContractV2(let args) = operation.hostFunction,
              case .fromAddress(let preimage) = args.contractIDPreimage else {
            Issue.record("expected createContractV2 from address"); return
        }
        #expect(preimage.salt.wrapped == salt)
    }

    // MARK: SAC

    @Test("Adresse des SAC testnet (XLM natif, USDC) : identique à sacForAsset")
    func sacAddresses() throws {
        #expect(try SACClient.contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: .testnet)
            == Fixture.xlmSAC)
        let usdc = Asset(type: AssetType.ASSET_TYPE_CREDIT_ALPHANUM4, code: "USDC", issuer: try KeyPair(accountId: config.usdcIssuer))!
        #expect(try SACClient.contractID(for: usdc, network: .testnet) == Fixture.usdcSAC)
    }

    @Test("Solde i128 → montant exact à 7 décimales, sans Double (y compris valeurs négatives et au-delà de 64 bits)")
    func i128Amounts() {
        #expect(SACClient.amount(fromUnits: SACClient.decimal(Int128PartsXDR(hi: 0, lo: 12_345_678))) == Decimal(string: "1.2345678")!)
        #expect(SACClient.amount(fromUnits: SACClient.decimal(Int128PartsXDR(hi: 0, lo: 0))) == 0)
        #expect(SACClient.decimal(Int128PartsXDR(hi: -1, lo: UInt64.max)) == -1)
        #expect(SACClient.decimal(Int128PartsXDR(hi: 1, lo: 0)) == Decimal(string: "18446744073709551616")!)
    }

    // MARK: Résolution (resolve.test.ts)

    private let accountA = "CAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private let accountB = "CBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

    @Test("Résolution : signIn sur le premier membre confirmé ; unknown (re-taper) dès qu'une recherche a échoué, jamais orphelin ni neuve ni enregistrée ; orphan seulement si tous les candidats ont refusé proprement ; newCard si rien ne nomme la carte ; enrolled si la Pocket se possède elle-même")
    func resolution() {
        let evidence = CardEvidence(tried: [
            .init(account: accountA, source: .hint, member: false),
            .init(account: accountB, source: .pocket, member: true),
        ])
        #expect(evidence.decide() == .signIn(account: accountB, source: .pocket))
        let withFailure = CardEvidence(tried: [.init(account: accountA, source: .hint, member: true)], failed: true)
        #expect(withFailure.decide() == .signIn(account: accountA, source: .hint), "Même si une autre recherche a échoué")

        let unknown = CardResolution.unknown(detail: "Couldn't check this card")
        #expect(CardEvidence(tried: [.init(account: accountA, source: .pocket, member: false)], failed: true).decide() == unknown)
        #expect(CardEvidence(failed: true).decide() == unknown)
        #expect(CardEvidence(tried: [.init(account: "CPURSE", source: .pocket, member: false)], failed: true, ownPocket: "CPURSE").decide() == unknown)

        #expect(CardEvidence(tried: [.init(account: accountA, source: .pocket, member: false)]).decide() == .orphan(lastKnown: accountA))
        #expect(CardEvidence().decide() == .newCard)
        #expect(CardEvidence(tried: [.init(account: "CPOCKETSELF", source: .pocket, member: false)]).decide() == .orphan(lastKnown: "CPOCKETSELF"))

        #expect(CardEvidence(tried: [.init(account: "CPURSE", source: .pocket, member: false)], ownPocket: "CPURSE").decide() == .enrolled)
        #expect(CardEvidence(tried: [.init(account: "COLDACCOUNT", source: .pocket, member: false)], ownPocket: "CPURSE").decide()
            == .orphan(lastKnown: "COLDACCOUNT"))
    }

    // MARK: recovery_id par simulation

    /// `pocket.set_owner` simulé sur testnet le 2026-12-11 (carte logicielle 1 du terminal, Pocket `CB267H…`), réponses
    /// brutes du RPC, telles quelles : la signature avec le mauvais `recovery_id` (0, le bon était 1), puis la bonne
    /// signature sur un appel qui ne correspond pas à l'entrée signée. Les deux n'ont que
    /// `HostError: Error(Auth, InvalidAction)` pour texte ; seule la première porte le code de la Pocket (#402).
    private static let wrongRecoveryID = #"""
    {"error":"HostError: Error(Auth, InvalidAction)","events":["AAAAAAAAAAAAAAAAAAAAAgAAAAAAAAADAAAADwAAAAdmbl9jYWxsAAAAAA0AAAAgde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAAPAAAACXNldF9vd25lcgAAAAAAABIAAAAAAAAAAPJP0sZ23y9H0UeLu6Erv+xkEKPd+Yg7gEn4uW1Dx5ay","AAAAAAAAAAAAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAACAAAAAAAAAAMAAAAPAAAAB2ZuX2NhbGwAAAAADQAAACB175/q5Ze4AwQB2Z8ftosIoFawP+MtEBwWyxvJ6e7FNwAAAA8AAAAMX19jaGVja19hdXRoAAAAEAAAAAEAAAADAAAADQAAACCTa6lC8JATKE92suwF6n7D/k0Bs167qeWrwi+BL6lmzgAAABAAAAABAAAAAgAAAA8AAAAJU2VjcDI1NmsxAAAAAAAAEQAAAAEAAAACAAAADwAAAAtyZWNvdmVyeV9pZAAAAAADAAAAAAAAAA8AAAAJc2lnbmF0dXJlAAAAAAAADQAAAEBOJy5faobGmIxJg9EPY3TpLYoEvRUvv6sH/h8M3Jo3iBZc5hxwrJ5XLn/yZvopOiM8IGHmFeg+RvWxAy8x11vaAAAAEAAAAAEAAAABAAAAEAAAAAEAAAACAAAADwAAAAhDb250cmFjdAAAABEAAAABAAAAAwAAAA8AAAAEYXJncwAAABAAAAABAAAAAQAAABIAAAAAAAAAAPJP0sZ23y9H0UeLu6Erv+xkEKPd+Yg7gEn4uW1Dx5ayAAAADwAAAAhjb250cmFjdAAAABIAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAAPAAAAB2ZuX25hbWUAAAAADwAAAAlzZXRfb3duZXIAAAA=","AAAAAAAAAAAAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAACAAAAAAAAAAIAAAAPAAAABWVycm9yAAAAAAAAAgAAAAAAAAGSAAAADgAAADZlc2NhbGF0aW5nIE9rKFNjRXJyb3JUeXBlOjpDb250cmFjdCkgZnJhbWUtZXhpdCB0byBFcnIAAA==","AAAAAAAAAAAAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAACAAAAAAAAAAIAAAAPAAAABWVycm9yAAAAAAAAAgAAAAkAAAAGAAAAEAAAAAEAAAADAAAADgAAAChmYWlsZWQgYWNjb3VudCBhdXRoZW50aWNhdGlvbiB3aXRoIGVycm9yAAAAEgAAAAF175/q5Ze4AwQB2Z8ftosIoFawP+MtEBwWyxvJ6e7FNwAAAAIAAAAAAAABkg==","AAAAAAAAAAAAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAACAAAAAAAAAAIAAAAPAAAABWVycm9yAAAAAAAAAgAAAAkAAAAGAAAADgAAAEhlc2NhbGF0aW5nIGVycm9yIHRvIFZNIHRyYXAgZnJvbSBmYWlsZWQgaG9zdCBmdW5jdGlvbiBjYWxsOiByZXF1aXJlX2F1dGg=","AAAAAAAAAAAAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAACAAAAAAAAAAEAAAAPAAAAA2xvZwAAAAAQAAAAAQAAAAMAAAAOAAAAHlZNIGNhbGwgdHJhcHBlZCB3aXRoIEhvc3RFcnJvcgAAAAAADwAAAAlzZXRfb3duZXIAAAAAAAACAAAACQAAAAY="],"latestLedger":6198778}
    """#
    private static let treeMismatch = #"""
    {"error":"HostError: Error(Auth, InvalidAction)","events":["AAAAAAAAAAAAAAAAAAAAAgAAAAAAAAADAAAADwAAAAdmbl9jYWxsAAAAAA0AAAAgde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAAPAAAACXNldF9vd25lcgAAAAAAABIAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTc=","AAAAAAAAAAAAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAACAAAAAAAAAAIAAAAPAAAABWVycm9yAAAAAAAAAgAAAAkAAAAGAAAAEAAAAAEAAAACAAAADgAAACZVbmF1dGhvcml6ZWQgZnVuY3Rpb24gY2FsbCBmb3IgYWRkcmVzcwAAAAAAEgAAAAF175/q5Ze4AwQB2Z8ftosIoFawP+MtEBwWyxvJ6e7FNw==","AAAAAAAAAAAAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAACAAAAAAAAAAIAAAAPAAAABWVycm9yAAAAAAAAAgAAAAkAAAAGAAAADgAAAEhlc2NhbGF0aW5nIGVycm9yIHRvIFZNIHRyYXAgZnJvbSBmYWlsZWQgaG9zdCBmdW5jdGlvbiBjYWxsOiByZXF1aXJlX2F1dGg=","AAAAAAAAAAAAAAABde+f6uWXuAMEAdmfH7aLCKBWsD/jLRAcFssbyenuxTcAAAACAAAAAAAAAAEAAAAPAAAAA2xvZwAAAAAQAAAAAQAAAAMAAAAOAAAAHlZNIGNhbGwgdHJhcHBlZCB3aXRoIEhvc3RFcnJvcgAAAAAADwAAAAlzZXRfb3duZXIAAAAAAAACAAAACQAAAAY="],"latestLedger":6198779}
    """#
    private static let refusingPocket = "CB267H7K4WL3QAYEAHMZ6H5WRMEKAVVQH7RS2EA4C3FRXSPJ53CTP7AR"

    private static func simulationFailure(_ json: String) throws -> StellarError {
        try #require(SorobanClient.failure(of: JSONDecoder().decode(SimulateTransactionResponse.self, from: Data(json.utf8))))
    }

    @Test("Refus qui font essayer le recovery_id suivant : 201/402 (Pocket), 301/502 (compte), 200/101 (nfc-nft), chacun pour son contrat seulement, avec ou sans le texte « failing with contract error » ; jamais une panne réseau ni un autre code ; #303 / #504 = dernière carte")
    func rejectionCodes() throws {
        let code = { (n: Int) in StellarError.simulationFailed("HostError: Error(Contract, #\(n))") as Error }
        for (codes, known) in [(RecoveryIDSearch.RejectionCode.pocket, [201, 402]), (RecoveryIDSearch.RejectionCode.account, [301, 502]), (RecoveryIDSearch.RejectionCode.nfcNft, [200, 101])] {
            for n in known { #expect(RecoveryIDSearch.isRejectedSignature(code(n), contractCodes: codes), "\(n)") }
        }
        #expect(RecoveryIDSearch.isRejectedSignature(StellarError.simulationFailed(#"["failing with contract error", 402]"#), contractCodes: RecoveryIDSearch.RejectionCode.pocket))
        // Autres codes du nouveau contrat : ce n'est pas un mauvais recovery_id.
        #expect(!RecoveryIDSearch.isRejectedSignature(code(401), contractCodes: RecoveryIDSearch.RejectionCode.pocket), "InvalidChip")
        #expect(!RecoveryIDSearch.isRejectedSignature(code(4020), contractCodes: RecoveryIDSearch.RejectionCode.pocket))
        #expect(!RecoveryIDSearch.isRejectedSignature(code(501), contractCodes: RecoveryIDSearch.RejectionCode.account), "UnknownCard")
        #expect(!RecoveryIDSearch.isRejectedSignature(StellarError.simulationFailed("Error(Contract, #2010)"), contractCodes: [201]))
        #expect(RecoveryIDSearch.isRejectedSignature(StellarError.simulationFailed("Error(Crypto, InvalidInput) recover_key_ecdsa"), contractCodes: nil))
        #expect(!RecoveryIDSearch.isRejectedSignature(StellarError.rpc("timeout"), contractCodes: [201]))
        #expect(!RecoveryIDSearch.isRejectedSignature(StellarError.simulationFailed("Error(Contract, #201)"), contractCodes: nil))

        #expect(CardMembershipClient.isLastCardRefusal(.simulationFailed("HostError: Error(Contract, #303)")))
        #expect(CardMembershipClient.isLastCardRefusal(.simulationFailed("HostError: Error(Contract, #504)")))
        #expect(!CardMembershipClient.isLastCardRefusal(.simulationFailed("HostError: Error(Contract, #503)")))

        // Réponse réelle du RPC : le mauvais recovery_id porte le code de la Pocket, pas celui d'un compte.
        let refusal = try Self.simulationFailure(Self.wrongRecoveryID)
        #expect(RecoveryIDSearch.isRejectedSignature(refusal, contractCodes: RecoveryIDSearch.RejectionCode.pocket))
        #expect(!RecoveryIDSearch.isRejectedSignature(refusal, contractCodes: RecoveryIDSearch.RejectionCode.account))
    }

    @Test("Recherche du recovery_id : passe au suivant sur chaque refus (rapporté avec son texte) et s'arrête sur le premier accepté ; une autre erreur remonte aussitôt, avec sa raison ; 4 refus = signatureRejected")
    func recoverySearchTriesTheNextID() async throws {
        let refusal = try Self.simulationFailure(Self.wrongRecoveryID)
        var attempts: [UInt32] = []
        var rejected: [UInt32] = []
        let found = try await RecoveryIDSearch.first(rejectionCodes: RecoveryIDSearch.RejectionCode.pocket, onRejected: { id, _ in rejected.append(id) }) { id -> String in
            attempts.append(id)
            if id < 2 { throw refusal }
            return "assembled"
        }
        #expect(found.result == "assembled")
        #expect(found.recoveryID == 2)
        #expect(attempts == [0, 1, 2])
        #expect(rejected == [0, 1])

        // Un arbre qui ne correspond pas n'est pas un mauvais recovery_id : il remonte au premier essai.
        let mismatch = try Self.simulationFailure(Self.treeMismatch)
        #expect(mismatch.localizedDescription.contains("Unauthorized function call for address: \(Self.refusingPocket)"))
        var tries = 0
        await #expect(throws: mismatch) {
            try await RecoveryIDSearch.first(rejectionCodes: RecoveryIDSearch.RejectionCode.pocket) { _ -> Int in
                tries += 1
                throw mismatch
            }
        }
        #expect(tries == 1)

        tries = 0
        await #expect(throws: StellarError.rpc("down")) {
            try await RecoveryIDSearch.first(rejectionCodes: [201]) { _ -> Int in
                tries += 1
                throw StellarError.rpc("down")
            }
        }
        #expect(tries == 1)

        do {
            _ = try await RecoveryIDSearch.first(rejectionCodes: [201]) { _ -> Int in throw StellarError.simulationFailed("Error(Contract, #201)") }
            Issue.record("expected signatureRejected")
        } catch StellarError.signatureRejected {
        } catch {
            Issue.record("expected signatureRejected, got \(error)")
        }
    }

    // MARK: Preuve de possession (DUOX, locale)

    @Test("Preuve de possession : DUOX = signature P-256 de sha256(F0F0 ‖ 8000 ‖ RndB ‖ défi[0..16]), acceptée y compris après low-S, et seuls les 16 premiers octets du défi comptent (ARCHITECTURE §3.1) ; autre défi, autre RndB, autre carte ou signature abîmée = refus ; Infineon vérifiée sur le téléphone, sans requête : sa clé est retrouvée, une autre clé ou un autre défi = refus ; signature d'une autre courbe = refus")
    func possession() async throws {
        let privateKey = P256.Signing.PrivateKey()
        let publicKey = try ChipPublicKey(privateKey.publicKey.x963Representation)
        let challenge = Data((0..<32).map { UInt8($0) })
        let rndB = Data(repeating: 0xAB, count: 16)
        let payload = CardPossession.p256Payload(rndB: rndB, challenge: challenge)
        #expect(payload.hexString == "f0f08000" + String(repeating: "ab", count: 16) + "000102030405060708090a0b0c0d0e0f")
        let raw = try privateKey.signature(for: SHA256.hash(data: payload)).rawRepresentation
        try CardPossession.verifyP256(publicKey: publicKey, challenge: challenge, signature: raw, rndB: rndB)
        try CardPossession.verifyP256(publicKey: publicKey, challenge: challenge, signature: try SignatureEncoding.lowS(raw, curve: .p256), rndB: rndB)
        var tail = challenge
        tail[31] = 0x99
        try CardPossession.verifyP256(publicKey: publicKey, challenge: tail, signature: raw, rndB: rndB)

        var otherChallenge = challenge
        otherChallenge[0] = 0x02
        #expect(throws: CardPossession.PossessionError.signatureMismatch) {
            try CardPossession.verifyP256(publicKey: publicKey, challenge: otherChallenge, signature: raw, rndB: rndB)
        }
        #expect(throws: CardPossession.PossessionError.signatureMismatch) {
            try CardPossession.verifyP256(publicKey: publicKey, challenge: challenge, signature: raw, rndB: Data(repeating: 0xAC, count: 16))
        }
        let otherCard = try ChipPublicKey(P256.Signing.PrivateKey().publicKey.x963Representation)
        #expect(throws: CardPossession.PossessionError.signatureMismatch) {
            try CardPossession.verifyP256(publicKey: otherCard, challenge: challenge, signature: raw, rndB: rndB)
        }
        var damaged = raw
        damaged[10] ^= 0xFF
        #expect(throws: CardPossession.PossessionError.signatureMismatch) {
            try CardPossession.verifyP256(publicKey: publicKey, challenge: challenge, signature: damaged, rndB: rndB)
        }

        // Infineon : vérifiée sur le téléphone aussi, sans simulation de `verify_for_card` (revue de sécurité F-02fca3b4d8).
        let infineon = try P256K.Signing.PrivateKey(dataRepresentation: Data(repeating: 0x07, count: 32), format: .uncompressed)
        let card = ChipKeyInfo(kind: .infineon2Go, publicKey: try ChipPublicKey(infineon.publicKey.dataRepresentation), pinActive: true)
        let k1Signature = try infineon.signature(for: HashDigest([UInt8](challenge))).compactRepresentation
        #expect(try CardPossession.verify(card: card, challenge: challenge, signed: .secp256k1(signature: k1Signature)) != nil)
        #expect(throws: CardPossession.PossessionError.signatureMismatch) {
            try CardPossession.verify(card: ChipKeyInfo(kind: .infineon2Go, publicKey: k1Key, pinActive: true), challenge: challenge,
                                      signed: .secp256k1(signature: k1Signature))
        }
        #expect(throws: CardPossession.PossessionError.signatureMismatch) {
            try CardPossession.verify(card: card, challenge: otherChallenge, signed: .secp256k1(signature: k1Signature))
        }
        #expect(throws: CardPossession.PossessionError.signatureMismatch) {
            try CardPossession.verify(card: card, challenge: challenge, signed: .p256(signature: k1Signature, rndB: rndB))
        }
    }

    @Test("RPC : la rafale de Grow part par vagues, un 429 est attendu puis repart ; après 30 s d'attente, il remonte")
    func rpcRateLimit() async throws {
        let request = URLRequest(url: URL(string: "https://rpc.lightsail.network")!)
        // Grow : quarante lectures d'un coup, la première refusée par le limiteur.
        let rpc = ThrottledRPC(refusals: 1)
        let burstTime = FakeTime()
        let gate = RPCGate(transport: { try await rpc.send($0) }, sleep: burstTime.sleep, now: burstTime.now)
        let statuses = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<40 { group.addTask { (try await gate.send(request).1 as? HTTPURLResponse)?.statusCode ?? 0 } }
            var statuses: [Int] = []
            for try await status in group { statuses.append(status) }
            return statuses
        }
        #expect(statuses == Array(repeating: 200, count: 40))
        #expect(await rpc.requests == 41)
        #expect(await rpc.peak <= RPCGate.inFlightLimit)

        // Limiteur saturé : 10 s, 10 s, 10 s, puis la réouverture tomberait après 30 s d'attente : le 429 remonte.
        let time = FakeTime()
        let saturated = ScriptedHTTP(Array(repeating: .init(status: 429, body: [:], retryAfter: "10"), count: 4))
        let (_, refused) = try await RPCGate(transport: saturated.send, sleep: time.sleep, now: time.now).send(request)
        #expect((refused as? HTTPURLResponse)?.statusCode == 429)
        #expect(saturated.requests.count == 4)
        #expect(time.slept == [.seconds(10), .seconds(10), .seconds(10)])
    }

    @Test("Délai retry-after : > 0 pris (plafonné à 10 s) ; absent, nul ou illisible → 5 s")
    func retryDelay() {
        #expect(RPCGate.retryDelay(retryAfter: "3") == .seconds(3))
        #expect(RPCGate.retryDelay(retryAfter: "60") == .seconds(10))
        #expect(RPCGate.retryDelay(retryAfter: "0.5") == .milliseconds(500))
        #expect(RPCGate.retryDelay(retryAfter: nil) == .seconds(5))
        #expect(RPCGate.retryDelay(retryAfter: "0") == .seconds(5))
        #expect(RPCGate.retryDelay(retryAfter: "soon") == .seconds(5))
    }

    // MARK: Aides

    private func setOwnerEntry(nonce: Int64) throws -> SorobanAuthorizationEntryXDR {
        try SorobanAuth.declaredEntry(
            authorizer: pocketK1,
            invocation: try SorobanAuth.contractInvocation(
                contract: pocketK1, function: "set_owner", arguments: try PocketClient.setOwnerArguments(newOwner: accountK1)
            ),
            nonce: nonce,
            expirationLedger: 1000
        )
    }

    /// Même entrée, credentials V2 (ce que renvoie une simulation Protocol 28).
    private func asV2(_ entry: SorobanAuthorizationEntryXDR) throws -> SorobanAuthorizationEntryXDR {
        SorobanAuthorizationEntryXDR(credentials: .addressV2(try SorobanAuth.addressCredentials(entry)), rootInvocation: entry.rootInvocation)
    }

    private func base64<T: XDREncodable>(_ value: T) throws -> String {
        Data(try XDREncoder.encode(value)).base64EncodedString()
    }
}

/// Faux serveur HTTP : renvoie les réponses prévues dans l'ordre et garde les requêtes reçues.
private final class ScriptedHTTP {
    struct Reply {
        let status: Int
        let body: [String: String]
        var retryAfter: String?
    }

    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    @Sendable func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let reply = replies.removeFirst()
        var headers = ["content-type": "application/json"]
        if let retryAfter = reply.retryAfter { headers["retry-after"] = retryAfter }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: headers)!
        return (try JSONSerialization.data(withJSONObject: reply.body), response)
    }
}

/// Un RPC derrière un limiteur : refuse les `refusals` premières requêtes (429, `retry-after: 0.2`), relève le
/// nombre de requêtes et le plus grand nombre en vol à la fois.
private actor ThrottledRPC {
    private var refusals: Int
    private var inFlight = 0
    private(set) var requests = 0
    private(set) var peak = 0

    init(refusals: Int) { self.refusals = refusals }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests += 1
        inFlight += 1
        peak = max(peak, inFlight)
        try await Task.sleep(for: .milliseconds(10))
        inFlight -= 1
        let refused = refusals > 0
        refusals -= 1
        let response = HTTPURLResponse(
            url: request.url!, statusCode: refused ? 429 : 200, httpVersion: nil, headerFields: refused ? ["retry-after": "0.2"] : [:]
        )!
        return (Data(), response)
    }
}

/// Une horloge qui n'avance que quand on dort.
private nonisolated final class FakeTime: Sendable {
    private let start = ContinuousClock.now
    private let state = Mutex((elapsed: Duration.zero, slept: [Duration]()))

    var slept: [Duration] { state.withLock { $0.slept } }

    @Sendable func now() -> ContinuousClock.Instant { start + state.withLock { $0.elapsed } }
    @Sendable func sleep(_ duration: Duration) async throws { state.withLock { $0.elapsed += duration; $0.slept.append(duration) } }
}

