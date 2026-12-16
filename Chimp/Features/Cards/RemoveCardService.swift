import Foundation

/// Ce dont le retrait d'une carte (G6) et la carte perdue (G7) ont besoin sur la chaîne. `ChainRemoveCardService`
/// (testnet, `CardMembershipClient` de `Core/`) dans l'app ; `MockRemoveCardService` pour le simulateur et les tests.
protocol RemoveCardService {
    /// `remove_card` déclaré, avec qui peut l'approuver ; refusé s'il ne resterait aucun signataire.
    func prepareRemoveCard(account: String, card: ChipPublicKey, signer: CardMembershipClient.RemovalSigner) async throws -> CardMembershipClient.PreparedRemoveCard
    func needsRefresh(_ prepared: CardMembershipClient.PreparedRemoveCard) async throws -> Bool
    /// Envoie `remove_card` ; renvoie le hash.
    func submitRemoveCard(_ prepared: CardMembershipClient.PreparedRemoveCard, signed: Approval) async throws -> String
    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool
}

/// Branché sur `Core/` : lectures et simulations sur le réseau de la session, envoi **uniquement** par le compte de frais.
struct ChainRemoveCardService: RemoveCardService {
    let config: ChimpNetworkConfig
    let payer: FeePayer

    init(config: ChimpNetworkConfig, payer: FeePayer? = nil) {
        self.config = config
        self.payer = payer ?? FeeAccounts.live(config).payer
    }

    private var client: SorobanClient { SorobanClient(config: config) }
    private var membership: CardMembershipClient { CardMembershipClient(client: client, config: config) }

    /// Avant le tap qui signe : le compte de frais de `account` peut payer l'envoi.
    func prepareRemoveCard(account: String, card: ChipPublicKey, signer: CardMembershipClient.RemovalSigner) async throws -> CardMembershipClient.PreparedRemoveCard {
        try await client.checkCanPay(try await payer(account))
        return try await membership.prepareRemoveCard(account: account, card: card, signer: signer)
    }

    func needsRefresh(_ prepared: CardMembershipClient.PreparedRemoveCard) async throws -> Bool {
        try await membership.needsRefresh(prepared)
    }

    func submitRemoveCard(_ prepared: CardMembershipClient.PreparedRemoveCard, signed: Approval) async throws -> String {
        try await membership.submitRemoveCard(prepared, signed: signed, feeSigner: try await payer(prepared.account))
    }

    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool {
        try await membership.hasCard(account: account, publicKey: publicKey)
    }
}

#if DESIGN_CATALOG || CHIMP_MOCKS
/// Fausse chaîne : le compte « perd » la carte comme sur la chaîne, rien ne part. Réglable pour chaque cas d'erreur.
final class MockRemoveCardService: RemoveCardService, @unchecked Sendable {
    enum Scenario: String, CaseIterable, Identifiable {
        /// Tout passe.
        case success
        /// Stellar injoignable pendant la simulation (avant le tap).
        case networkBeforeTap
        /// Stellar injoignable à l'envoi, une fois.
        case networkWhileRemoving
        /// Le compte refuse : dernière carte (`#303`), vu seulement à l'envoi.
        case lastCardAtSubmit
        /// Envoyé, mais la relecture voit encore la carte (pas encore confirmé).
        case notConfirmedYet

        var id: String { rawValue }
    }

    let scenario: Scenario
    var delay: Duration
    private(set) var memberKeys: [ChipPublicKey]
    let passkeys: [PasskeySigner]
    private(set) var submitCount = 0
    private var failuresLeft = 1
    private let ledger: UInt32 = 1000

    init(members: [ChipPublicKey], passkeys: [PasskeySigner] = [], scenario: Scenario = .success, delay: Duration = .milliseconds(600)) {
        self.memberKeys = members
        self.passkeys = passkeys
        self.scenario = scenario
        self.delay = delay
    }

    func prepareRemoveCard(account: String, card: ChipPublicKey, signer: CardMembershipClient.RemovalSigner) async throws -> CardMembershipClient.PreparedRemoveCard {
        try await Task.sleep(for: delay)
        if scenario == .networkBeforeTap { throw StellarError.rpc("The request timed out.") }
        let approvers = try CardMembershipClient.removalApprovers(Approvers(cards: memberKeys, passkeys: passkeys), card: card, signer: signer)
        let declared = try DeclaredAuthorization(
            authorizer: account,
            invocation: try SorobanAuth.contractInvocation(
                contract: account, function: "remove_card", arguments: CardMembershipClient.removeCardArguments(publicKey: card)
            ),
            passphrase: ChimpNetworkConfig.testnet.passphrase, expirationLedger: ledger + SorobanAuth.expirationLedgers, nonce: 7
        )
        return CardMembershipClient.PreparedRemoveCard(
            account: account, removedCard: card, signer: signer,
            authorization: declared,
            approvers: approvers
        )
    }

    func needsRefresh(_ prepared: CardMembershipClient.PreparedRemoveCard) async throws -> Bool {
        SorobanAuth.needsRefresh(expirationLedger: prepared.authorization.expirationLedger, currentLedger: ledger)
    }

    func submitRemoveCard(_ prepared: CardMembershipClient.PreparedRemoveCard, signed: Approval) async throws -> String {
        try await Task.sleep(for: delay)
        submitCount += 1
        if case .card(let tapped) = signed, !prepared.approvers.cards.contains(tapped.card.publicKey) {
            throw ChipError.cardNotAccepted(tapped: tapped.card.publicKey)
        }
        switch scenario {
        case .networkWhileRemoving where failuresLeft > 0:
            failuresLeft -= 1
            throw StellarError.rpc("The request timed out.")
        case .lastCardAtSubmit:
            throw CardMembershipClient.MembershipError.lastCard
        case .notConfirmedYet:
            return String(repeating: "e", count: 64)
        default:
            memberKeys.removeAll { $0 == prepared.removedCard }
            return String(repeating: "e", count: 64)
        }
    }

    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool { memberKeys.contains(publicKey) }
}
#endif
