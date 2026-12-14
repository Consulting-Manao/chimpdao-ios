import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// L'app signe l'arbre que ses adaptateurs déclarent, avant toute simulation (`AuthorizedCall`) : un arbre faux ne
/// serait refusé qu'à la simulation qui suit le tap. Ces arbres sont donc tenus, octet pour octet, contre des entrées
/// enregistrées sur testnet le 2026-10-14 (ledger 5187971) : simulation « recording » d'un swap Soroswap 1 XLM → USDC et
/// d'un dépôt de 1 XLM dans le vault DeFindex XLM, au nom d'un Main account. Rien n'a été signé.
struct RecordedAuthTreeTests {
    private let account = "CCDO6J7WOGPTKZA73FWECCIJ75TTOMHMCWLEGPYWIFCNSINM63UJDDYB"
    private let router = "CCJUD55AG6W5HAI5LRVNKAE5WDP5XGZBUDS5WNTIVDU7O264UZZE7BRD"
    private let pair = "CCBX3NZTCQLQFSPG7HBOKL4P2RVPOPVFHDNRTOSCCJWBTPL2GHEH7RQS"
    private let xlm = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
    private let usdc = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"
    private let vault = "CCLV4H7WTLJQ7ATLHBBQV2WW3OINF3FOY5XZ7VPHZO7NH3D2ZS4GFSF6"

    static let recordedSwap = "AAAAAgAAAAGG7yf2cZ81ZB/ZbEEJCf9nNzDsFZZDPxZBRNkhrPbokX0F9MqkqhQyAAAAAAAAAAEAAAAAAAAAAZNB96A3rdOBHVxq1QCdsN/bmyGg5ds2aKjp92vcpnJPAAAAHHN3YXBfZXhhY3RfdG9rZW5zX2Zvcl90b2tlbnMAAAAFAAAACgAAAAAAAAAAAAAAAACYloAAAAAKAAAAAAAAAAAAAAAAAA9CQAAAABAAAAABAAAAAgAAABIAAAAB15KLcsJwPM/q9+uf9O9NUEpVqLl5/JtFDqLIQrTRzmEAAAASAAAAAVBFzV7Acpp2j9WtAlBYUt9PAo3Ogw5axSIJukhIOy8BAAAAEgAAAAGG7yf2cZ81ZB/ZbEEJCf9nNzDsFZZDPxZBRNkhrPbokQAAAAUAAAAA9IZXAAAAAAEAAAAAAAAAAdeSi3LCcDzP6vfrn/TvTVBKVai5efybRQ6iyEK00c5hAAAACHRyYW5zZmVyAAAAAwAAABIAAAABhu8n9nGfNWQf2WxBCQn/Zzcw7BWWQz8WQUTZIaz26JEAAAASAAAAAYN9tzMUFwLJ5vnC5S+P1Gr3PqU42xm6QhJsGb16Mch/AAAACgAAAAAAAAAAAAAAAACYloAAAAAA"
    static let recordedDeposit = "AAAAAgAAAAGG7yf2cZ81ZB/ZbEEJCf9nNzDsFZZDPxZBRNkhrPbokUZKHUlqAKcyAAAAAAAAAAEAAAAAAAAAAZdeH/aa0w+CazhDCurW25DS7K7Hb5/V58u+0+x6zLhiAAAAB2RlcG9zaXQAAAAABAAAABAAAAABAAAAAQAAAAoAAAAAAAAAAAAAAAAAmJaAAAAAEAAAAAEAAAABAAAACgAAAAAAAAAAAAAAAACYloAAAAASAAAAAYbvJ/ZxnzVkH9lsQQkJ/2c3MOwVlkM/FkFE2SGs9uiRAAAAAAAAAAEAAAABAAAAAAAAAAHXkotywnA8z+r365/0701QSlWouXn8m0UOoshCtNHOYQAAAAh0cmFuc2ZlcgAAAAMAAAASAAAAAYbvJ/ZxnzVkH9lsQQkJ/2c3MOwVlkM/FkFE2SGs9uiRAAAAEgAAAAGXXh/2mtMPgms4Qwrq1tuQ0uyux2+f1efLvtPsesy4YgAAAAoAAAAAAAAAAAAAAAAAmJaAAAAAAA=="

    private func recorded(_ base64: String) throws -> [UInt8] {
        try XDREncoder.encode(try SorobanAuthorizationEntryXDR(fromBase64: base64).rootInvocation)
    }

    @Test("Swap Soroswap et dépôt DeFindex : l'arbre déclaré est exactement celui que la chaîne demande ; un montant changé ne l'est plus")
    func declaredTreesMatchTheChain() throws {
        func swap(amountIn: Int128) throws -> [UInt8] {
            let call = ContractCall(contract: router, function: "swap_exact_tokens_for_tokens", arguments: [
                ContractArgument.i128(amountIn), ContractArgument.i128(1_000_000), .vec([try ContractArgument.address(xlm), try ContractArgument.address(usdc)]),
                try ContractArgument.address(account), .u64(4_102_444_800),
            ])
            let shape = SoroswapAuthShape(router: router, pair: pair)
            return try XDREncoder.encode(try DeclaredInvocations.build(root: call, authorizers: [.account(account)], shape: shape)[0].invocation)
        }
        #expect(try swap(amountIn: 10_000_000) == recorded(Self.recordedSwap))
        #expect(try swap(amountIn: 10_000_001) != recorded(Self.recordedSwap))

        let deposit = ContractCall(contract: vault, function: "deposit", arguments: [
            .vec([ContractArgument.i128(10_000_000)]), .vec([ContractArgument.i128(10_000_000)]), try ContractArgument.address(account), .bool(true),
        ])
        let declared = try DeclaredInvocations.build(root: deposit, authorizers: [.account(account)], shape: DeFindexAuthShape(underlying: [vault: xlm]))
        #expect(try XDREncoder.encode(declared[0].invocation) == recorded(Self.recordedDeposit))
    }
}
