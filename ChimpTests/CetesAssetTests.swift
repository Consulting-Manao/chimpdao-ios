import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 5, étape 1 : CETES d'Etherfuse comme actif de l'app, reconnu **par l'adresse exacte de son contrat**,
/// jamais par son code (il existe au moins quinze autres « CETES » sur testnet, relevés sur Horizon le 2026-10-15).
struct CetesAssetTests {
    /// SAC du CETES d'Etherfuse (émetteur sandbox `GC3CW7…UPS4`).
    static let cetes = "CC72F57YTPX76HAA64JQOEGHQAPSADQWSY5DWVBR66JINPFDLNCQYHIC"
    /// SAC d'un autre « CETES » de testnet (émetteur `GAAV6W…SXUC`), sans rapport avec Etherfuse.
    static let otherCetes = "CD4RNB7OSWXXR6KNIUVWT2YKBMNTR6R4DD4FHZYRMN7ICEI3YOMG2C3H"

    @Test("CETES reconnu par son adresse exacte (le SAC de CETES:GC3CW7…UPS4), jamais par son code : absent de la liste blanche et ignoré de l'Activity pour un autre « CETES »")
    func byAddress() async throws {
        // La liste blanche
        do {
            let config = ChimpNetworkConfig.testnet
            let assets = try SACClient.stellarAssets(config: config)
            #expect(assets.first { $0.code == "CETES" }?.contract == Self.cetes)
            let issuer = try #require(config.integrations?.etherfuse?.issuer)
            #expect(issuer == "GC3CW7EDYRTWQ635VDIGY6S4ZUF5L6TQ7AA4MWS7LEQDBLUSZXV7UPS4")
            let asset = try #require(Asset(canonicalForm: "CETES:\(issuer)"))
            #expect(try SACClient.contractID(for: asset, network: .custom(passphrase: config.passphrase)) == Self.cetes)
            #expect(!assets.contains { $0.contract == Self.otherCetes })
        }
        // Activity : un transfert du vrai CETES est une ligne « CETES », celui d'un autre est ignoré
        do {
            let map = Dictionary(uniqueKeysWithValues: try SACClient.stellarAssets(config: .testnet).map { ($0.contract, $0.code) })
            func records(_ contract: String) async -> [ActivityRecord] {
                await ChainActivityHistory.records(
                    from: [ActivityHistoryTests.transfer(contract: contract, from: ActivityHistoryTests.adminTopic, to: ActivityHistoryTests.accountTopic)],
                    account: ActivityHistoryTests.account, drawers: [ActivityHistoryTests.account], assets: map, known: []
                )
            }
            let row = try #require(await records(Self.cetes).first)
            #expect(row.assetCode == "CETES")
            #expect(row.amount == Decimal(string: "2.5"))
            #expect(await records(Self.otherCetes).isEmpty, "Un code ne suffit jamais : seule l'adresse du contrat compte")
        }
    }

    @Test("CETES ne s'envoie pas : absent d'Envoyer et de Move, ni « Pay again » ni « Send back » ; présent dans le swap")
    func notSendable() {
        #expect(SendAsset.sendable == [.usdc, .xlm])
        #expect(!SendAsset.cetes.isSendable)
        #expect(SendAsset.swappable == [.xlm, .usdc, .cetes, .usdy, .solvbtc, .xsolvbtc])
        #expect(!SendAsset.usdy.isSendable, "L'USDY d'Ondo non plus : swap seulement")
        let received = ActivityRecord(
            id: "r", event: .transfer, hash: "r", from: ActivityHistoryTests.admin, to: ActivityHistoryTests.account,
            assetCode: "CETES", amount: 10, at: .now, isLocal: false
        )
        #expect(ActivityViewModel.prefill(for: received, kind: .received) == nil)
        let usdc = ActivityRecord(
            id: "u", event: .transfer, hash: "u", from: ActivityHistoryTests.admin, to: ActivityHistoryTests.account,
            assetCode: "USDC", amount: 10, at: .now, isLocal: false
        )
        #expect(ActivityViewModel.prefill(for: usdc, kind: .received)?.asset == .usdc)
    }

    @Test("Saisie et affichage : 7 décimales tapables (Max rend tout le solde), affichage à 2 décimales tronquées")
    func formatting() {
        let locale = Locale(identifier: "en_US")
        #expect(SendAsset.cetes.maxFractionDigits == 7)
        #expect(SendAsset.cetes.formattedWithCode(Decimal(string: "131.3418012")!, locale: locale) == "131.3418012 CETES")
        #expect(SendAsset.cetes.displayedWithCode(Decimal(string: "1820.4099")!, locale: locale) == "1,820.4 CETES")
        #expect(SendAsset(code: "CETES") == .cetes)
    }
}
