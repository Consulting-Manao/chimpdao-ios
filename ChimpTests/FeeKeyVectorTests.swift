import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// La clé du compte de frais se dérive comme ailleurs, octet pour octet : une passkey synchronisée doit redonner le
/// même compte de frais, donc le même Main, sur chaque appareil et dans chaque app qui suit la même règle.
/// Vecteurs publiés : SLIP-10 ed25519, vecteur 1 ; puis une sortie PRF fixe passée par `deriveKey` de Ghostsig (JS),
/// jusqu'au compte de frais et aux Main qu'il déploie avec un sel fixe.
struct FeeKeyVectorTests {
    @Test("SLIP-10 ed25519, vecteur 1 : maître et m/0'/1'/2'/2'/1000000000'")
    func slip10PublishedVector() throws {
        let seed = Data(hex: "000102030405060708090a0b0c0d0e0f")!
        #expect(FeeKey.seed(prf: seed, path: []).hexString == "2b4be7f19ee27bbf30c667b642d5f4aa69fd169872f8fc3059c08ebae2eb19e7")
        let leaf = FeeKey.seed(prf: seed, path: [0, 1, 2, 2, 1_000_000_000])
        #expect(leaf.hexString == "8f94d394a8e8fd6b1bc2f3f49f5c47e385281d5c17e65324b0f62483e37e8793")
        #expect(Data(try FeeKey.keyPair(seed: leaf).publicKey.bytes).hexString == "3c24da049451555d51a7014a37337aa4e12d41e485abccfa46b47dfb2af54b7a")
    }

    @Test("PRF → m/44'/148'/0' → compte de frais → Main, comme Ghostsig")
    func prfToFeeAccountToMain() throws {
        let prf = Data((1...32).map { UInt8($0) })
        let seed = FeeKey.seed(prf: prf)
        #expect(seed.hexString == "a2a5ca19ab1b110833dedbc549b13b9c50a515f12259f0bddc875d22222b8f7b")
        let fee = try FeeKey.keyPair(seed: seed).accountId
        #expect(fee == "GCCEZQBG5KTHWXPU3FJWHWISNIUHENXKXZKY4QMVA4BL3ZRLGIBPLRFY")
        let salt = Data(repeating: 7, count: 32)
        #expect(try ChimpAccountClient.predictedAddress(deployer: fee, salt: salt, network: .testnet)
            == "CBXY6D7K4E375GS3PMFDYAVYY2FW3HSM4JTR2FHXGYJFUJFPR72YHKZJ")
        #expect(try ChimpAccountClient.predictedAddress(deployer: fee, salt: salt, network: .public)
            == "CB5PCIB3WJ346LHL3YOUENAU5NUHJTKEEQVMZ4NGWARFUMBWAJS37OHW")
    }

    @Test("SEP-52, Test 3 : le secret maître au chemin m/44'/148'/0'")
    func sep52PublishedVector() throws {
        let master = Data(hex: "150df9e3ab10f3f8f1428d723a6539662e181ec8781355396cec5fc2ce08d760")!
        #expect(try FeeKey.keyPair(seed: FeeKey.seed(prf: master)).accountId == "GDU4DGABAZWLFZGULPL5L6G3DTILN4CY2YECXJCPQ5POADE65K4A6CUY")
    }

    /// Garde : le compte de frais ne signe que ses propres transactions, et jamais au-dessus du plafond (une RPC qui
    /// gonflerait les frais viderait le compte de la personne) ; il ne dépense pas des frais pour rendre une poussière.
    @Test("Le compte de frais refuse une autre source et des frais au-dessus du plafond, et ne rend au Main qu'un excédent qui vaut une transaction")
    func feeAccountSignsOnlyItsOwnUnderTheCap() throws {
        let fee = FeeAccount(keyPair: try FeeKey.keyPair(seed: FeeKey.seed(prf: Data(count: 32))), network: .mainnet)
        func transaction(source: String, fee stroops: UInt32) throws -> Transaction {
            try Transaction(
                sourceAccount: try Account(accountId: source, sequenceNumber: 0),
                operations: [try PaymentOperation(sourceAccountId: nil, destinationAccountId: source, asset: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, amount: 1)],
                memo: Memo.none, maxOperationFee: stroops
            )
        }
        _ = try fee.sign(try transaction(source: fee.address, fee: UInt32(fee.cap)), network: .public)
        #expect(throws: FeeAccountError.aboveCap(fee: fee.cap + 1, cap: fee.cap)) {
            try fee.sign(try transaction(source: fee.address, fee: UInt32(fee.cap + 1)), network: .public)
        }
        #expect(throws: StellarError.self) {
            try fee.sign(try transaction(source: ChimpNetworkConfig.mainnet.legacyDeployer, fee: 100), network: .public)
        }

        // L'excédent ne part au Main que s'il vaut une transaction, et seulement une fois le compte resté calme.
        func state(excess: Int64) -> FeeAccountState {
            FeeAccountState(address: fee.address, sequence: 1, balance: FeeAccount.keep + excess, subentries: 0, lastModifiedLedger: 100)
        }
        let quiet = 100 + FeeAccount.quietLedgers
        #expect(state(excess: FeeAccount.sweepAtLeast - 1).sweep(latestLedger: quiet) == nil)
        #expect(state(excess: FeeAccount.sweepAtLeast).sweep(latestLedger: quiet) == FeeAccount.sweepAtLeast)
        #expect(state(excess: FeeAccount.sweepAtLeast).sweep(latestLedger: quiet - 1) == nil)
    }
}
