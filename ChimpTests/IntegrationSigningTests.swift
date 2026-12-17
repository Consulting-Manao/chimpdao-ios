import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 1, étape 4 : préparation de la signature d'un appel d'intégration (portage de `earnSignedCall`).
/// Vecteur : l'entrée déclarée par une Pocket pour un swap Soroswap, construite comme `build` de `preSignedAuthEntries`
/// (`chip-auth.ts`) avec un nonce fixe, et son digest V1 (`authPayloadHash`), avec `@stellar/stellar-sdk` 17.0.1.
/// Principe 9 : refus d'une autorisation expirée ou presque, nonce neuf à chaque préparation.
struct IntegrationSigningTests {
    private let passphrase = ChimpNetworkConfig.testnet.passphrase
    private let account = "CB3NR2OIEHWKYSS2ZBTFDTZVSQCNJQNHOSJMQZU2N5KSWE3TLFWYVLGP"
    private let pocket = "CDGWNZPBHLWML4Z4SFSFLO2NRYV6566CFRM2E5ZRZE74AIXO6FYCS437"
    private let soroswapRouter = "CCJUD55AG6W5HAI5LRVNKAE5WDP5XGZBUDS5WNTIVDU7O264UZZE7BRD"
    private let chimpRouter = "CAOL3K7VQTDZELQMKTAJB3WUQGL5JLXJKZ2Y44F77NH4CZNLW5I755XI"
    private let pair = "CCBX3NZTCQLQFSPG7HBOKL4P2RVPOPVFHDNRTOSCCJWBTPL2GHEH7RQS"
    private let xlm = Fixture.xlmSAC
    private let usdc = Fixture.usdcSAC
    private let vault = "CCLV4H7WTLJQ7ATLHBBQV2WW3OINF3FOY5XZ7VPHZO7NH3D2ZS4GFSF6"
    private let card = MockChipReader.secp256k1Key

    /// Le swap de `auth-tree.test.ts` (1 000 000 de XLM, minimum 1, échéance 0), autorisé par la Pocket.
    private func pocketSwap() throws -> ContractCall {
        try SoroswapCalls.swap(router: soroswapRouter, amountIn: 1_000_000, minimumOut: 1, path: [xlm, usdc], to: pocket, deadline: 0)
    }

    private var shape: SoroswapAuthShape { SoroswapAuthShape(router: soroswapRouter, pair: pair) }

    private func prepared(nonce: Int64 = 1_234_567_890_123_456_789) throws -> PreparedIntegrationCall {
        let call = try pocketSwap()
        let invocation = try IntegrationCallClient.declaredInvocation(call: call, authorizer: .pocket(pocket), shape: shape)
        let declared = try DeclaredAuthorization(
            authorizer: pocket, invocation: invocation, passphrase: passphrase, expirationLedger: 1000 + SorobanAuth.expirationLedgers, nonce: nonce
        )
        return PreparedIntegrationCall(authorizer: .pocket(pocket), call: call, declared: declared, approvers: Approvers(cards: [card]))
    }

    @Test("Pocket, swap : entrée déclarée et digest identiques au terminal, expiration = ledger + 120, seule sa carte signe")
    func pocketSwapEntry() throws {
        let prepared = try prepared()
        #expect(try base64(prepared.entry) == "AAAAAQAAAAHNZuXhOuzF8zyRZFW7TY4r7vvCLFmidzHJP8Ai7vFwKREiEPR96YEVAAAEYAAAAAEAAAAAAAAAAZNB96A3rdOBHVxq1QCdsN/bmyGg5ds2aKjp92vcpnJPAAAAHHN3YXBfZXhhY3RfdG9rZW5zX2Zvcl90b2tlbnMAAAAFAAAACgAAAAAAAAAAAAAAAAAPQkAAAAAKAAAAAAAAAAAAAAAAAAAAAQAAABAAAAABAAAAAgAAABIAAAAB15KLcsJwPM/q9+uf9O9NUEpVqLl5/JtFDqLIQrTRzmEAAAASAAAAAVBFzV7Acpp2j9WtAlBYUt9PAo3Ogw5axSIJukhIOy8BAAAAEgAAAAHNZuXhOuzF8zyRZFW7TY4r7vvCLFmidzHJP8Ai7vFwKQAAAAUAAAAAAAAAAAAAAAEAAAAAAAAAAdeSi3LCcDzP6vfrn/TvTVBKVai5efybRQ6iyEK00c5hAAAACHRyYW5zZmVyAAAAAwAAABIAAAABzWbl4TrsxfM8kWRVu02OK+77wixZoncxyT/AIu7xcCkAAAASAAAAAYN9tzMUFwLJ5vnC5S+P1Gr3PqU42xm6QhJsGb16Mch/AAAACgAAAAAAAAAAAAAAAAAPQkAAAAAA")
        #expect(prepared.digest.hexString == "0e3176cd23b3e619a3ad7cd9ed4a2606c832457b68916ede9596443c17a2c89a")
        #expect(prepared.expirationLedger == 1120)
        #expect(prepared.preparedAtLedger == 1000)
        #expect(prepared.approvers == Approvers(cards: [card]))
        #expect(prepared.nonce == 1_234_567_890_123_456_789)
    }

    @Test("Enveloppe : ChipAuth pour une Pocket, AccountAuth pour le Main ; une passkey ou une carte étrangère ne signent rien")
    func envelopes() throws {
        let chipAuth = try ChipAuthEncoding.chipAuthSecp256k1(signature: Data(repeating: 0x11, count: 64), recoveryID: 1)
        let tapped = Approval.card(CardSignatures(
            card: ChipKeyInfo(kind: .infineon2Go, publicKey: card, pinActive: true), signatures: [.secp256k1(signature: Data(repeating: 0x11, count: 64))]
        ))
        let only = Approvers(cards: [card])
        #expect(try base64(tapped.signature(approvers: only, pocket: true, recoveryID: 1)) == base64(chipAuth))
        #expect(try base64(tapped.signature(approvers: only, pocket: false, recoveryID: 1))
            == base64(ChipAuthEncoding.accountAuth(publicKey: card, chipAuth: chipAuth)))
        #expect(throws: ChipError.cardNotAccepted(tapped: card)) {
            try tapped.signature(approvers: Approvers(cards: [MockChipReader.p256Key]), pocket: false, recoveryID: 1)
        }
        let key = Data([0x04]) + Data(repeating: 9, count: 64)
        let passkey = Approval.passkey(PasskeySignature(
            key: key, assertion: PasskeyAssertion(credentialID: Data([1]), authenticatorData: Data(count: 37), clientDataJSON: Data("{}".utf8), signature: Data(count: 64), userHandle: nil)
        ))
        let main = Approvers(cards: [card], passkeys: [PasskeySigner(publicKey: key, credentialID: Data([1]), relyingPartyIDHash: Data(count: 32))])
        #expect(throws: PasskeyError.self, "Une Pocket ne prend jamais de passkey") {
            try passkey.signature(approvers: main, pocket: true, recoveryID: 0)
        }
        #expect(throws: PasskeyError.self, "Une passkey que le compte ne liste pas") {
            try passkey.signature(approvers: only, pocket: false, recoveryID: 0)
        }
    }

    @Test("Avant le tap : nonce neuf à chaque préparation, autorisation expirée ou à moins de 20 ledgers de l'expiration refusée, appel que la forme ne revendique pas (ou au nom d'un autre) refusé avant tout réseau")
    func guardsBeforeTheTap() throws {
        // Nonce neuf à chaque préparation : deux préparations du même swap n'ont ni le même nonce ni le même digest
        do {
            let first = try prepared(nonce: SorobanAuth.randomNonce())
            let second = try prepared(nonce: SorobanAuth.randomNonce())
            #expect(first.nonce != second.nonce)
            #expect(first.digest != second.digest)
            // Une signature de la carte vaut pour un seul digest, donc pour un seul nonce : la rejouer sur une autre
            // préparation ne correspond à rien, et rejouer la même entrée est refusé par Stellar (nonce déjà consommé).
            #expect(try prepared(nonce: 7).digest == prepared(nonce: 7).digest)
        }
        // Autorisation expirée ou à moins de 20 ledgers de l'expiration : refusée avant le tap
        do {
            try IntegrationCallClient.checkFresh(expirationLedger: 1120, currentLedger: 1100)
            for current: UInt32 in [1101, 1119, 1120, 1121, 5000] {
                #expect(throws: IntegrationCallClient.SigningError.authorizationExpiring(expirationLedger: 1120, currentLedger: current)) {
                    try IntegrationCallClient.checkFresh(expirationLedger: 1120, currentLedger: current)
                }
            }
        }
        // Appel que la forme ne revendique pas : refusé avant tout réseau
        do {
            let deposit = try DeFindexCalls.deposit(vault: vault, from: pocket, units: 1)
            #expect(throws: DeclaredInvocations.DeclarationError.self) {
                try IntegrationCallClient.declaredInvocation(call: deposit, authorizer: .pocket(pocket), shape: shape)
            }
            // Le bon appel, mais au nom d'un autre autorisateur : refusé aussi.
            #expect(throws: DeclaredInvocations.DeclarationError.self) {
                try IntegrationCallClient.declaredInvocation(call: try pocketSwap(), authorizer: .account(account), shape: shape)
            }
        }
    }

    @Test("Swap puis dépôt dans un lot du router, un seul autorisateur : un arbre, chaque jambe avec sa prise")
    func swapThenDepositBatch() throws {
        let legs = [
            try SoroswapCalls.swap(router: soroswapRouter, amountIn: 10_000_000, minimumOut: 1_000_000, path: [xlm, usdc], to: pocket, deadline: 0),
            try DeFindexCalls.deposit(vault: vault, from: pocket, units: 5_000_000),
        ]
        let root = try RouterBatch.call(router: chimpRouter, caller: pocket, legs: legs)
        let invocation = try IntegrationCallClient.declaredInvocation(
            call: root, legs: legs, authorizer: .pocket(pocket), shape: ComposedShape(shape, DeFindexAuthShape(underlying: [vault: xlm]))
        )
        #expect(invocation.subInvocations.count == 2)
        #expect(try invocation.subInvocations[0].subInvocations.map { try base64($0) }
                == [try base64(try TokenShape.transfer(token: xlm, from: pocket, to: pair, units: 10_000_000).invocation())])
        #expect(try invocation.subInvocations[1].subInvocations.map { try base64($0) }
                == [try base64(try TokenShape.transfer(token: xlm, from: pocket, to: vault, units: 5_000_000).invocation())])
    }

    private func base64<T: XDREncodable>(_ value: T) throws -> String {
        Data(try XDREncoder.encode(value)).base64EncodedString()
    }
}
