import Foundation
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 1, étape 6 : adresses des intégrations dans `Config/` (portage de `contractsProblems`).
struct IntegrationConfigTests {
    private let config = ChimpNetworkConfig.testnet

    private var knownAssetCodes: Set<String> {
        Set(((try? SACClient.stellarAssets(config: config)) ?? []).map(\.code))
    }

    private var reserved: [String] {
        [config.contracts.factory, config.contracts.collection, config.contracts.nfcNft, config.contracts.router]
    }

    @Test("Table testnet cohérente (adresses valides, aucune répétée ni prise à ChimpDAO, actifs connus, SAC du CETES calculé) ; décisions du 2026-10-14 : vault XLM seulement (USDC exclu), Blend sous-jacent, CETES sur le bac à sable")
    func testnetTable() throws {
        let integrations = try #require(config.integrations)
        #expect(integrations.problems(passphrase: config.passphrase, knownAssetCodes: knownAssetCodes, reserved: reserved).isEmpty)
        #expect(integrations.defindexVaults.map(\.assetCode) == ["XLM"])
        #expect(!integrations.defindexVaults.contains { $0.vault == "CBMVK2JK6NTOT2O4HNQAIQFJY232BHKGLIMXDVQVHIIZKDACXDFZDWHN" })
        #expect(integrations.defindexVaults[0].underlyingProtocols.contains("Blend"))
        #expect(integrations.etherfuse?.stablebonds.map(\.code) == ["CETES"])
        #expect(integrations.etherfuse?.priceAPI.host == "api.sand.etherfuse.com")
    }

    /// De l'argent réel : ces adresses sont épinglées, les changer doit être un geste conscient.
    @Test("Mainnet : la tranche 3, Aquarius, Ondo et XOXNO, aux adresses relues sur la chaîne le 2026-12-11 ; le vault USDC de Meru, relu le 2026-12-17")
    func mainnetTable() throws {
        let mainnet = ChimpNetworkConfig.mainnet
        let integrations = try #require(mainnet.integrations)
        let known = Set(try SACClient.stellarAssets(config: mainnet).map(\.code))
        let chimp = [mainnet.contracts.factory, mainnet.contracts.collection, mainnet.contracts.nfcNft, mainnet.contracts.router]
        #expect(integrations.problems(passphrase: mainnet.passphrase, knownAssetCodes: known, reserved: chimp).isEmpty)

        #expect(integrations.soroswap?.router == "CAG5LRYQ5JVEUI5TEID72EYOVX44TTUJT5BQR2J6J77FH65PCCFAJDDH")
        #expect(integrations.soroswap?.factory == "CA4HEQTL2WPEUYKYKCDOHCDNIV4QHNJ7EL4J4NQ6VADP7SYHVRYZ7AW2")
        #expect(integrations.soroswap != IntegrationConfig.testnet.soroswap)

        // Deux vaults, un pot chacun : l'XLM d'abord (Peridot, sur Blend ; l'admin du testnet garde le premier), puis
        // l'USDC de Meru, avec chaque protocole où ses stratégies peuvent placer l'argent, nommés dans l'avertissement.
        #expect(integrations.defindexVaults.map(\.vault) == [
            "CCB2AR5X3KP4WQKE7HNSUSDS7SHFMC2WPVSZ2ZXJ6DHXOKHFFKOZE6GK", "CB2THYH3SMWJQJUIDTZ6IJU5GJHIIBVBI4SI5NCNBG6BPQJL6UJSWGKE",
        ])
        #expect(integrations.defindexVaults.map(\.assetCode) == ["XLM", "USDC"])
        #expect(try SACClient.stellarAssets(config: mainnet).first { $0.code == "USDC" }?.contract == "CCW67TSZV3SSS2HXMBQ5JFGCKJNXKZM7UQUWUZPUTHXSTZLEO7SJMI75")
        #expect(mainnet.vaultLabels[integrations.defindexVaults[0].vault] == .init(name: "DeFindex XLM", protocols: "DeFindex → Blend"))
        #expect(mainnet.vaultLabels[integrations.defindexVaults[1].vault]
            == .init(name: "DeFindex USDC", protocols: "DeFindex → Sentora, Gami, Blend, Precept"))

        // CETES : le contrat est bien le SAC de cet émetteur sur ce réseau, et le prix vient de la production.
        #expect(integrations.etherfuse?.issuer == "GCRYUGD5NVARGXT56XEZI5CIFCQETYHAPQQTHO2O3IQZTHDH4LATMYWC")
        #expect(integrations.etherfuse?.stablebonds.map(\.contract) == ["CAL6ER2TI6CTRAY6BFXWNWA7WTYXUXTQCHUBCIBU5O6KM3HJFG6Z6VXV"])
        #expect(integrations.etherfuse?.priceAPI.absoluteString == "https://api.etherfuse.com")
        #expect(integrations.ondo?.issuer == "GAJMPX5NBOG6TQFPQGRABJEEB2YE7RFRLUKJDZAZGAD5GFX4J7TADAZ6")
        #expect(integrations.ondo?.usdy.contract == "CB3YA656OYIHU57657I5KGSBRHE5I3OZU4VFC22PYAOANFZHEWNYGAGP")
        #expect(integrations.redstone == IntegrationConfig.testnet.redstone, "RedStone lit le mainnet pour les deux réseaux")
        #expect(mainnet.issuedAssets.map(\.code) == ["CETES", "USDY"])

        // Aquarius : le seul protocole qui a des pools pour les CETES, l'USDY et le SolvBTC sur le mainnet.
        #expect(integrations.aquarius?.router == "CBQDHNBFBZYE4MKPWBSJOPIYLW4SFSXAXUTSXJN76GNKYVYPCKWC6QUK")

        #expect(integrations.xoxno?.controller == "CAUCMIN5KSXEVZ7NMXR3LZATGD5EFIEUI5XWTFLYRO2R5OTXI22WE5JX")
        #expect(integrations.xoxno?.pool == "CBXRNDQMAJFG4VUKMKFEMFS75UUXE2SPSNV4LEEFCSNBCN66PYRWBKXO")
        #expect(integrations.xoxno?.positionNFT == "CAWCSG77AY2W24QZ6ZXLHZU4UXEFHZBM6EI4A4IF7JB5CTY4XND3TI6C")
        #expect(integrations.xoxno?.hubID == 1 && integrations.xoxno?.spokeID == 1)
        #expect(integrations.sentora == nil)
        #expect(integrations.solv == nil, "Vault Solv sur liste noire (2026-12-11)")
        #expect(integrations.cctp == nil && integrations.nearIntents == nil && integrations.rozo == nil)
    }

    @Test("Un réseau n'a que les protocoles qu'on lui donne : les absents ne sont ni un problème ni empruntés à un autre réseau, le swap n'interroge que les protocoles configurés (Soroswap d'abord) et ne propose que les actifs connus du réseau")
    func networkHasOnlyItsProtocols() throws {
        // Un réseau n'a que les protocoles qu'on lui donne : les absents ne sont ni un problème, ni empruntés à un autre réseau
        do {
            #expect(IntegrationConfig().problems(passphrase: config.passphrase, knownAssetCodes: knownAssetCodes, reserved: reserved).isEmpty)

            let only = IntegrationConfig(soroswap: IntegrationConfig.testnet.soroswap)
            #expect(only.problems(passphrase: config.passphrase, knownAssetCodes: ["XLM", "USDC"], reserved: reserved).isEmpty)
            #expect(only.aquarius == nil && only.etherfuse == nil && only.xoxno == nil && only.ondo == nil && only.solv == nil)
            #expect(only.sentora == nil && only.redstone == nil && only.cctp == nil && only.nearIntents == nil && only.rozo == nil)
            #expect(only.defindexVaults.isEmpty)

            // Un protocole présent reste vérifié, même seul.
            let broken = IntegrationConfig(aquarius: .init(router: "not-an-address"))
            let problems = broken.problems(passphrase: config.passphrase, knownAssetCodes: [], reserved: [])
            #expect(problems == ["aquarius.router is not a C-address: \"not-an-address\""])
        }
        // Le swap n'interroge que les protocoles configurés, Soroswap d'abord
        do {
            let reader = ScriptedReader()
            func ids(_ integrations: IntegrationConfig?) -> [String] {
                ChainSwapService.swapAdapters(for: integrations, hub: nil, reader: reader).map(\.id)
            }
            let both = IntegrationConfig.testnet
            #expect(ids(both) == ["soroswap", "aquarius"])
            #expect(ids(IntegrationConfig(soroswap: both.soroswap)) == ["soroswap"])
            #expect(ids(IntegrationConfig(aquarius: both.aquarius)) == ["aquarius"])
            #expect(ids(IntegrationConfig()).isEmpty)
            #expect(ids(nil).isEmpty)
        }
        // Le swap ne propose que les actifs connus du réseau : tous sur le testnet, ceux que le mainnet configure
        do {
            func offered(_ config: ChimpNetworkConfig) throws -> [SendAsset] {
                SendAsset.swappable(amongCodes: try SACClient.stellarAssets(config: config).map(\.code))
            }
            #expect(try offered(.testnet) == SendAsset.swappable)
            #expect(try offered(ChimpNetworkConfig.mainnet) == [.xlm, .usdc, .cetes, .usdy])
            #expect(SendAsset.swappable(amongCodes: []).isEmpty)
        }
    }

    @Test("Problèmes détectés : adresse mal formée, adresse répétée ou de ChimpDAO, actif inconnu, deux vaults du même actif, SAC qui ne correspond pas")
    func problemsAreReported() {
        let base = IntegrationConfig.testnet
        let broken = IntegrationConfig(
            soroswap: .init(router: "not-an-address", factory: config.contracts.router),
            aquarius: .init(router: config.contracts.nfcNft),
            defindexVaults: [
                .init(vault: base.defindexVaults[0].vault, assetCode: "EURC", name: "EURC vault", underlyingProtocols: []),
                .init(vault: base.aquarius!.router, assetCode: "EURC", name: "EURC again", underlyingProtocols: ["DeFindex"]),
            ],
            etherfuse: .init(
                issuer: base.etherfuse!.issuer,
                stablebonds: [.init(code: "CETES", contract: base.defindexVaults[0].vault)],
                priceAPI: URL(string: "http://api.etherfuse.com/")!
            ),
            cctp: .init(
                forwarder: "not-an-address", tokenMessengerMinter: base.cctp!.tokenMessengerMinter,
                messageTransmitter: base.cctp!.tokenMessengerMinter, localDomain: 27, sourceChains: [27: "Stellar"]
            ),
            nearIntents: .init(api: URL(string: "http://1click.chaindefuser.com")!, quoteRecipient: Fixture.account, refundAccount: "intents.near"),
            rozo: .init(
                api: URL(string: "http://intentapitestnet.rozo.ai")!, appId: "rozoDemo", sourceChainId: "84532", sourceChainName: "Base", sourceNetworkName: "Base Sepolia",
                sourceToken: "0x036cbd", stellarChainId: "1500", stellarToken: base.rozo!.stellarToken,
                minimumAmount: 2, maximumAmount: 1, payoutAccounts: [Fixture.account]
            ),
            xoxno: .init(
                controller: base.cctp!.tokenMessengerMinter, pool: "not-an-address", positionNFT: base.xoxno!.positionNFT,
                assetCodes: ["EURC"], hubID: 1, spokeID: 1
            ),
            ondo: .init(issuer: base.ondo!.issuer, usdy: .init(code: "USDY", contract: base.etherfuse!.stablebonds[0].contract)),
            redstone: .init(
                rpc: URL(string: "http://rpc.lightsail.network")!, passphrase: base.redstone!.passphrase, oracle: "not-an-address",
                decimals: 8, mainnetAssets: ["USDY": "G-not-a-contract"], maximumAge: 1
            ),
            sentora: .init(vault: base.defindexVaults[0].vault, assetCode: "EURC", name: "Sentora EURC", escrow: "not-an-address"),
            solv: .init(solvBTC: base.solv!.solvBTC, xSolvBTC: base.solv!.xSolvBTC, vault: "not-an-address", oracle: base.solv!.vault, name: base.solv!.name)
        )
        let problems = broken.problems(passphrase: config.passphrase, knownAssetCodes: knownAssetCodes, reserved: reserved)
        #expect(problems.contains { $0.hasPrefix("soroswap.router is not a C-address") })
        #expect(problems.contains("soroswap.factory repeats an address used elsewhere"))
        #expect(problems.contains("aquarius.router repeats an address used elsewhere"))
        #expect(problems.contains("defindexVaults[EURC vault] names unknown asset \"EURC\""))
        #expect(problems.contains("defindexVaults[EURC vault] names no underlying protocol"))
        #expect(problems.contains("defindexVaults[EURC again] repeats asset \"EURC\""), "Un pot par actif : deux vaults du même actif se confondraient")
        #expect(problems.contains("etherfuse.CETES repeats an address used elsewhere"))
        #expect(problems.contains { $0.hasPrefix("etherfuse.CETES is not the SAC of CETES:") })
        #expect(problems.contains("etherfuse.priceAPI is not https"))
        #expect(problems.contains { $0.hasPrefix("ondo.USDY is not the SAC of USDY:") })
        #expect(problems.contains("redstone.rpc is not https"))
        #expect(problems.contains("redstone.oracle is not a C-address"))
        #expect(problems.contains("redstone.mainnetAssets[USDY] is not a C-address"))
        #expect(problems.contains("sentora.vault repeats an address used elsewhere"))
        #expect(problems.contains { $0.hasPrefix("sentora.escrow is not a C-address") })
        #expect(problems.contains("sentora names unknown asset \"EURC\""))
        #expect(problems.contains { $0.hasPrefix("solv.vault is not a C-address") })
        #expect(problems.contains { $0.hasPrefix("cctp.forwarder is not a C-address") })
        #expect(problems.contains("cctp.messageTransmitter repeats an address used elsewhere"))
        #expect(problems.contains("cctp.sourceChains names Stellar's own domain"))
        #expect(problems.contains("nearIntents.api is not https"))
        #expect(problems.contains("nearIntents.quoteRecipient is not a G-address"))
        #expect(problems.contains("rozo.api is not https"))
        #expect(problems.contains("rozo.payoutAccounts has a non-G address: \"CCDO6J7WOGPTKZA73FWECCIJ75TTOMHMCWLEGPYWIFCNSINM63UJDDYB\""))
        #expect(problems.contains("rozo amount bounds are inverted"))
        #expect(problems.contains("rozo.sourceToken is not an EVM address"))
        #expect(problems.contains("xoxno.controller repeats an address used elsewhere"))
        #expect(problems.contains { $0.hasPrefix("xoxno.pool is not a C-address") })
        #expect(problems.contains("xoxno names unknown asset \"EURC\""))
    }
}
