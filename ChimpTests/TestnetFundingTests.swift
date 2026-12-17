import Foundation
import stellarsdk
import Testing
@testable import ChimpDAO

// Mode admin (CHIMP_ADMIN) : absent de la Release, donc du schéma « Chimp Release Tests ».
#if CHIMP_ADMIN

/// Étape 5B : argent de test (mode admin, testnet). Portage de `chain.fund` / `fundFromAdmin` (`chain/stellar.ts`) et du
/// `FundBlock` (`Settings.tsx`). Vecteur XDR calculé avec `@stellar/stellar-sdk` 17.0.1.
@MainActor
struct TestnetFundingTests {
    private static let main = Fixture.account
    private static let pocket = "CCGYGX2HBP464WZWXHHFOMS25CMIBKH3PUKOKRESOM3Z2W4UJRLLJ72Q"
    private static let admin = try! KeyPair.generateRandomKeyPair()

    /// Le financeur d'un réseau simulé, sans les vraies pauses entre deux essais de friendbot.
    private func funder(_ network: FakeFundingNetwork, withKey: Bool = true) -> TestnetFunder {
        var funder = TestnetFunder(
            keyStore: InMemoryAdminKeyStore(seed: withKey ? Self.admin.secretSeed : nil),
            network: network
        )
        funder.sleep = { _ in }
        return funder
    }

    @Test("`transfer` de 1000 XLM, admin → Main account : opération identique au SDK JS")
    func transferOperationVector() throws {
        let token = try SACClient.contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: .testnet)
        #expect(token == Fixture.xlmSAC)
        let operation = try SACClient.transferOperation(
            token: token, from: "GBLWPGXVH47YGMODIUHZJ7FETRISFU3TB7JGADTRIMU36OLWJ7PYEZ6M", to: Self.main,
            units: TestnetFunder.fundUnits
        )
        let encoded = Data(try XDREncoder.encode(try operation.toXDR())).base64EncodedString()
        #expect(encoded == "AAAAAAAAABgAAAAAAAAAAdeSi3LCcDzP6vfrn/TvTVBKVai5efybRQ6iyEK00c5hAAAACHRyYW5zZmVyAAAAAwAAABIAAAAAAAAAAFdnmvU/P4Mxw0UPlPyknFEi03MP0mAOcUMpvzl2T9+CAAAAEgAAAAGG7yf2cZ81ZB/ZbEEJCf9nNzDsFZZDPxZBRNkhrPbokQAAAAoAAAAAAAAAAAAAAAJUC+QAAAAAAA==")
    }

    @Test("Financer une adresse : C depuis l'admin (1000 XLM), admin rechargé par friendbot sous 2000 XLM ou si son solde est illisible, friendbot qui flanche puis répond ou abandonne, G par friendbot sans clé admin, adresses refusées")
    func fundStory() async throws {
        // Adresse C, admin à 2000 XLM ou plus : pas de friendbot, 1000 XLM (10 000 000 000 stroops) depuis l'admin.
        let rich = FakeFundingNetwork(adminBalance: 2000)
        try await funder(rich).fund(Self.pocket)
        #expect(rich.friendbotCalls.isEmpty)
        #expect(rich.transfers == [.init(from: Self.admin.accountId, to: Self.pocket, units: 10_000_000_000)])

        // Admin sous 2000 XLM, ou solde illisible (compté 0, comme le terminal) : rechargé par friendbot, puis le transfert.
        for balance in [Decimal(string: "1999.9999999"), nil] {
            let poor = FakeFundingNetwork(adminBalance: balance)
            try await funder(poor).fund(Self.main)
            #expect(poor.friendbotCalls == [Self.admin.accountId])
            #expect(poor.transfers.map(\.to) == [Self.main])
        }

        // Friendbot qui flanche deux fois puis répond : le transfert part ; qui ne répond jamais : le dernier motif, aucun transfert.
        let flaky = FakeFundingNetwork(adminBalance: 0, friendbotFailures: 2)
        try await funder(flaky).fund(Self.main)
        #expect(flaky.transfers.count == 1)
        let down = FakeFundingNetwork(adminBalance: 0, friendbotFailures: 10)
        await #expect(throws: FundingError.friendbot("Friendbot refused: 502")) { try await self.funder(down).fund(Self.main) }
        #expect(down.friendbotCalls.count > 1, "Friendbot est réessayé")
        #expect(down.transfers.isEmpty)

        // Adresse G : friendbot directement, sans clé admin.
        let open = FakeFundingNetwork(adminBalance: 5000)
        let account = try KeyPair.generateRandomKeyPair().accountId
        #expect(try await funder(open, withKey: false).fund(account) == nil)
        #expect(open.friendbotCalls == [account])
        #expect(open.transfers.isEmpty)

        // Adresse C sans clé admin, ou adresse invalide : erreur, rien n'est envoyé.
        let untouched = FakeFundingNetwork(adminBalance: 5000)
        await #expect(throws: FundingError.noAdminKey) { try await self.funder(untouched, withKey: false).fund(Self.main) }
        await #expect(throws: FundingError.unsupportedAddress) { try await self.funder(untouched).fund("hello") }
        await #expect(throws: FundingError.unsupportedAddress) { try await self.funder(untouched).fund(String(Self.main.dropLast()) + "A") }
        #expect(untouched.transfers.isEmpty)
        #expect(untouched.friendbotCalls.isEmpty)
    }

    @Test("Send test money : le montant demandé vers une adresse C ou un compte G ouvert ; un G inconnu est ouvert par friendbot")
    func sendTestMoney() async throws {
        let account = try KeyPair.generateRandomKeyPair().accountId
        let fresh = try KeyPair.generateRandomKeyPair().accountId
        let network = FakeFundingNetwork(adminBalance: 5000)
        network.openAccounts = [Self.admin.accountId, account]
        let bank = funder(network)
        #expect(try await bank.send(Self.pocket, units: 1_200_000_000) == .sent(hash: "hash"))
        #expect(try await bank.send(account, units: 50_000_000) == .sent(hash: "hash"))
        #expect(network.transfers == [
            .init(from: Self.admin.accountId, to: Self.pocket, units: 1_200_000_000),
            .init(from: Self.admin.accountId, to: account, units: 50_000_000),
        ])
        #expect(try await bank.send(fresh, units: 50_000_000) == .openedByFriendbot)
        #expect(network.friendbotCalls == [fresh] && network.transfers.count == 2, "Pas de transfert vers un compte G pas encore ouvert")
        await #expect(throws: FundingError.unsupportedAddress) { try await bank.send("SNOTANADDRESS", units: 1) }
    }

    // MARK: FundBlock

    private func session(cards: [SavedCard]) -> AppSession {
        var wallet = LocalWallet()
        wallet.account = SavedAccount(address: Self.main, cards: cards)
        return AppSession(store: InMemoryLocalWalletStore(wallet), config: .testnet)
    }

    @Test("« Fund this account » : le Main account, puis la Pocket de chaque carte (mémorisée, sinon la factory), chaque adresse à son tour ; succès, ou « k/N funded — premier motif »")
    func fundBlock() async {
        let cardKey = Fixture.infineonKey
        let otherKey = Fixture.duoxKey
        let chain = FakeCardsChain(members: [cardKey, otherKey], pockets: [otherKey: "COTHER"])
        let saved = SavedCard(publicKey: cardKey.hex, chip: "infineon2Go", tokenID: 7, pocket: Self.pocket, name: "Banana", color: "banana")
        let funding = MockTestnetFunding(failing: [Self.pocket])
        funding.delay = .zero
        let model = AdminFundModel(session: session(cards: [saved]), chain: chain, funder: funding)
        await model.loadTargets()
        #expect(model.targets.map(\.address) == [Self.main, Self.pocket, "COTHER"])
        #expect(model.targets.map(\.label) == ["Main account", "Banana's wallet", "Card's wallet"])

        await model.fund()
        #expect(funding.funded == [Self.main, "COTHER"])
        #expect(model.message == .failed("2/3 funded — Friendbot refused: 502"))

        funding.failing = []
        await model.fund()
        #expect(model.message == .ok("Funded 3 balances. Pull to refresh the Wallet."))
    }

    @Test("Chimp Admin sans compte sur le téléphone : rien à financer ; « Any address » : seule une adresse G ou C de 56 caractères est financée")
    func withoutAccount() async {
        let session = AppSession(store: InMemoryLocalWalletStore(), config: .testnet)
        let funding = MockTestnetFunding()
        funding.delay = .zero
        let model = AdminFundModel(session: session, chain: FakeCardsChain(members: [], pockets: [:]), funder: funding)
        await model.loadTargets()
        await model.fund()
        #expect(model.targets.isEmpty)
        #expect(model.message == .failed("Nothing to fund yet — sign in or add a card first"))

        let wallet = String(repeating: "C", count: 56)
        for bad in ["", "hello", String(repeating: "S", count: 56), String(wallet.dropLast())] {
            model.customAddress = bad
            #expect(model.customTarget == nil, "Refusé : \(bad)")
            await model.fundCustom()
        }
        #expect(funding.funded.isEmpty)
        model.customAddress = "  " + wallet.lowercased() + "\n"
        #expect(model.customTarget == wallet)
        await model.fundCustom()
        #expect(funding.funded == [wallet])
        #expect(model.message == .ok("Sent 1000 test XLM to CCCCCC…CCCC."))
    }
}

// MARK: Faux

@MainActor
private final class FakeFundingNetwork: FundingNetwork {
    struct Transfer: Equatable {
        let from: String
        let to: String
        let units: UInt64
    }

    let adminBalance: Decimal?
    /// Comptes G ouverts sur le réseau (`nil` : tous) ; un autre compte n'a pas de solde lisible.
    var openAccounts: Set<String>?
    var friendbotFailures: Int
    private(set) var friendbotCalls: [String] = []
    private(set) var transfers: [Transfer] = []

    init(adminBalance: Decimal?, friendbotFailures: Int = 0) {
        self.adminBalance = adminBalance
        self.friendbotFailures = friendbotFailures
    }

    func nativeBalance(of account: String) async throws -> Decimal {
        if let openAccounts, !openAccounts.contains(account) { throw StellarError.rpc("404 not found") }
        guard let adminBalance else { throw URLError(.timedOut) }
        return adminBalance
    }

    func friendbot(_ address: String) async throws {
        friendbotCalls.append(address)
        if friendbotFailures > 0 {
            friendbotFailures -= 1
            throw FundingError.friendbot("Friendbot refused: 502")
        }
    }

    func transferXLM(from admin: KeyPair, to address: String, units: UInt64) async throws -> String {
        transfers.append(Transfer(from: admin.accountId, to: address, units: units))
        return "hash"
    }
}

@MainActor
private final class FakeCardsChain: WalletChain {
    let members: [ChipPublicKey]
    let pockets: [ChipPublicKey: String]

    init(members: [ChipPublicKey], pockets: [ChipPublicKey: String]) {
        self.members = members
        self.pockets = pockets
    }

    func cards(of account: String) async throws -> [AccountCard] { members.map { AccountCard(publicKey: $0, curve: .secp256k1) } }
    func balances(of address: String) async throws -> [AssetAmount] { [] }
    func pocket(of card: ChipPublicKey) async throws -> String? { pockets[card] }
    func tokenID(of card: ChipPublicKey) async throws -> UInt32 { 1 }
}
#endif
