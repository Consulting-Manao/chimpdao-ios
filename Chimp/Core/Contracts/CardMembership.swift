import Foundation
import stellarsdk

/// Ajouter une carte à un compte, découpé pour l'iPhone en avant / pendant / après chaque tap.
/// Portage de `assertAddable` et `startAddCard` (`modules/card/useCardCeremonies.ts`), `purseAction` et
/// `linkCardToAccount` (`modules/card/ceremonies.ts`), `addCard` (`chain/provisioning.ts`).
///
/// Ordre du terminal, « les pointeurs d'abord à l'entrée » : 1) la **nouvelle carte** signe `pocket.set_owner(compte)`
/// (ordre 1, sa Pocket l'autorise) ; 2) une **carte déjà membre** signe `account.add_card(CardSigner{nouvelle})` (le
/// compte l'autorise, n'importe laquelle de ses cartes). Chaque étape relit la chaîne et se saute si elle est déjà
/// faite : une cérémonie interrompue reprend sans rien refaire (« a failed run resumes instead of duplicating »).
struct CardMembershipClient {
    let client: SorobanClient
    let config: ChimpNetworkConfig

    enum MembershipError: Error, Equatable, LocalizedError {
        /// Pas de Pocket : la carte n'a pas été enregistrée par ChimpDAO (`linkCardToAccount` : « not been set up »).
        case notEnrolled
        /// La carte est déjà dans ce compte, et sa Pocket le nomme : il n'y a rien à faire.
        case alreadyInAccount
        /// La carte est encore membre d'un autre compte : elle doit être **donnée** par son titulaire, pas prise
        /// (`assertAddable` : « That card belongs to another account »).
        case belongsToAnotherAccount(String)
        /// `remove_card` : c'est la dernière carte du compte (`ChimpAccount::LastCard`, `#303`). Le contrat refuse ;
        /// l'app le vérifie avant tout tap (le terminal masque alors le bouton, `canUnlink`).
        case lastCard
        /// `remove_card` : la carte n'est pas (ou plus) dans ce compte : rien à retirer.
        case notInAccount

        var errorDescription: String? {
            switch self {
            case .notEnrolled: "This card has not been set up by ChimpDAO yet."
            case .alreadyInAccount: "This card is already on this account."
            case .belongsToAnotherAccount(let account): "That card belongs to another account (\(account))."
            case .lastCard: "This is the only card on this account. The account refuses to lose its last card."
            case .notInAccount: "This card isn't on this account."
            }
        }
    }

    /// Ce que `checkAddable` a établi pour la nouvelle carte.
    struct AddableCard: Equatable, Sendable {
        let state: CardState
        /// Sa Pocket (elle existe : sinon, `notEnrolled`).
        let pocket: String
        /// `purseAction` = « repoint » : la Pocket ne nomme pas encore ce compte, la carte doit signer `set_owner`.
        let needsLink: Bool
        /// Déjà dans `cards()` du compte (cérémonie reprise) : `add_card` sera sauté.
        let isMember: Bool
    }

    var accounts: ChimpAccountClient { ChimpAccountClient(client: client, config: config) }

    // MARK: Avant le premier tap de la nouvelle carte

    /// `assertAddable` + `readCardState`. Une carte peut entrer si elle est neuve (sa Pocket pointe vers elle-même) ou
    /// orpheline (sa Pocket nomme un compte qui ne la liste plus). Refusée si elle est encore listée par un autre compte.
    /// Les lectures remontent leurs erreurs au lieu de répondre « ajoutable » : une panne réseau ne doit jamais faire
    /// prendre la carte d'un autre compte (« There is no safe default »). Sur une Pocket, `has_card` « trappe » : c'est
    /// une réponse (« pas un compte »), pas une panne.
    func checkAddable(_ key: ChipPublicKey, to account: String) async throws -> AddableCard {
        let source = try config.readAccount()
        let state = try await ChainCardResolver.readCardState(
            key, source: try PocketClient.copy(source),
            factory: PocketFactoryClient(client: client, contract: config.contracts.factory),
            nfcNft: NfcNftClient(client: client, defaultContract: config.contracts.nfcNft, collection: config.contracts.collection),
            pocketClient: PocketClient(client: client)
        )
        guard let pocket = state.pocket, let owner = state.pocketOwner else { throw MembershipError.notEnrolled }
        let isMember = try await accounts.hasCard(account: account, publicKey: key, source: try PocketClient.copy(source))
        let needsLink = owner != account
        if isMember {
            guard needsLink else { throw MembershipError.alreadyInAccount }
        } else if needsLink, owner != pocket {
            let listed: Bool
            do {
                listed = try await accounts.hasCard(account: owner, publicKey: key, source: try PocketClient.copy(source))
            } catch let error as StellarError where error.isContractTrap {
                listed = false
            }
            if listed { throw MembershipError.belongsToAnotherAccount(owner) }
        }
        return AddableCard(state: state, pocket: pocket, needsLink: needsLink, isMember: isMember)
    }

    // MARK: set_owner (nouvelle carte, ordre 1)

    /// Avant le tap qui signe : l'entrée `set_owner(compte)` que la Pocket autorise (ledger actuel + 120, nonce aléatoire).
    func declareLink(pocket: String, account: String) async throws -> DeclaredAuthorization {
        try PocketClient.declareSetOwner(
            pocket: pocket, newOwner: account, passphrase: config.passphrase,
            currentLedger: try await client.latestLedger(), nonce: try SorobanAuth.randomNonce()
        )
    }

    /// Après le tap : signature posée, simulation (`recovery_id`), frais par le compte de frais, envoi. Renvoie le hash.
    func submitLink(_ declared: DeclaredAuthorization, pocket: String, account: String, curve: ChipCurve,
                    signed: ChipSignedDigest, feeSigner: FeeAccount) async throws -> String {
        let prepared = try await PocketClient(client: client).prepareSigned(
            declared: declared, pocket: pocket, function: "set_owner", arguments: try PocketClient.setOwnerArguments(newOwner: account),
            curve: curve, signed: signed, source: try await client.source(paidBy: feeSigner)
        )
        return try await client.refitAndSubmit(prepared.transaction, feeSigner: feeSigner)
    }

    // MARK: set_upgrade_policy (prise en main, CLIENT-INTEGRATION §6.9)

    /// Une carte livrée `Managed` passe `Manual` à sa prise en main : l'option automatique est un choix du titulaire, plus
    /// tard, sur la page « Code » de la carte.
    static let manualPolicyArguments = [ChipAuthEncoding.upgradePolicy(managed: false)]

    /// Avant le tap : `set_upgrade_policy(Manual)` à signer au même tap que `set_owner`, si la Pocket est encore
    /// `Managed` ; sinon `nil` (déjà `Manual`, ou code trop ancien pour en avoir une). Une panne réseau remonte : mieux
    /// vaut un nouvel essai qu'une carte restée `Managed`.
    func declarePolicy(pocket: String) async throws -> DeclaredAuthorization? {
        guard try await ContractUpdateClient(client: client, config: config).upgradePolicy(pocket) == true else { return nil }
        return try await AuthorizedCall.declare(
            try SorobanAuth.contractInvocation(contract: pocket, function: "set_upgrade_policy", arguments: Self.manualPolicyArguments),
            authorizer: pocket, client: client, passphrase: config.passphrase
        )
    }

    /// **Avant** `set_owner`, à chaque essai : la politique `Manual` si la Pocket est encore `Managed` (`signed` est la
    /// signature prise au tap ; une reprise ne renvoie pas une signature consommée), puis `apply_upgrade_policy`, sans
    /// signature, même quand `Manual` était déjà là : un essai précédent a pu l'enregistrer sans l'appliquer. Une Pocket
    /// trop ancienne pour avoir une politique n'a rien à faire. Un échec remonte : la carte n'est pas liée.
    func submitPolicy(_ signed: (declared: DeclaredAuthorization, signature: ChipSignedDigest)?, pocket: String, curve: ChipCurve, feeSigner: FeeAccount) async throws {
        let updates = ContractUpdateClient(client: client, config: config)
        guard let managed = try await updates.upgradePolicy(pocket) else { return }
        if managed {
            guard let signed else { throw StellarError.invalidResponse("the card's wallet is Managed, and no Manual signature was taken") }
            let prepared = try await PocketClient(client: client).prepareSigned(
                declared: signed.declared, pocket: pocket, function: "set_upgrade_policy", arguments: Self.manualPolicyArguments,
                curve: curve, signed: signed.signature, source: try await client.source(paidBy: feeSigner)
            )
            _ = try await client.refitAndSubmit(prepared.transaction, feeSigner: feeSigner)
        }
        try await updates.applyUpgradePolicy(pocket, feeSigner: feeSigner)
    }

    // MARK: add_card (signé pour le compte)

    /// Arguments de `add_card(card: CardSigner)` (`scCardSigner(pubBytesFromHex(newPublicKey), newCurve)`).
    static func addCardArguments(publicKey: ChipPublicKey, curve: ChipCurve) -> [SCValXDR] {
        [ChipAuthEncoding.cardSigner(publicKey: publicKey, curve: curve)]
    }

    /// `add_card` prêt pour l'approbation : l'entrée déclarée du compte et qui peut l'approuver.
    struct PreparedAddCard {
        let account: String
        let newCard: ChipPublicKey
        let newCurve: ChipCurve
        let authorization: DeclaredAuthorization
        /// Cartes et passkeys du compte, la nouvelle carte exclue : une carte ne peut pas s'inviter elle-même.
        let approvers: Approvers

        var digest: Data { authorization.digest }
    }

    /// Avant l'approbation : cartes et passkeys du compte, puis l'entrée `add_card` déclarée.
    func prepareAddCard(account: String, newCard: ChipPublicKey, curve: ChipCurve) async throws -> PreparedAddCard {
        var approvers = try await accounts.approvers(account: account, source: try config.readAccount())
        approvers.cards.removeAll { $0 == newCard }
        let authorization = try await AuthorizedCall.declare(
            try SorobanAuth.contractInvocation(contract: account, function: "add_card", arguments: Self.addCardArguments(publicKey: newCard, curve: curve)),
            authorizer: account, client: client, passphrase: config.passphrase
        )
        return PreparedAddCard(
            account: account, newCard: newCard, newCurve: curve, authorization: authorization, approvers: approvers
        )
    }

    /// Juste avant le tap : l'autorisation a-t-elle encore 20 ledgers devant elle ? Sinon, la préparer de nouveau.
    func needsRefresh(_ prepared: PreparedAddCard) async throws -> Bool {
        SorobanAuth.needsRefresh(expirationLedger: prepared.authorization.expirationLedger, currentLedger: try await client.latestLedger())
    }

    /// Après l'approbation : elle va dans l'entrée (`AuthorizedCall.assembled`), frais par le compte de frais, envoi.
    /// Renvoie le hash.
    func submitAddCard(_ prepared: PreparedAddCard, signed: Approval, feeSigner: FeeAccount) async throws -> String {
        let transaction = try await AuthorizedCall.assembled(
            client: client, source: try await client.source(paidBy: feeSigner),
            contract: prepared.account, function: "add_card",
            arguments: Self.addCardArguments(publicKey: prepared.newCard, curve: prepared.newCurve),
            entry: prepared.authorization.entry, approval: signed, approvers: prepared.approvers
        )
        return try await client.refitAndSubmit(transaction, feeSigner: feeSigner)
    }

    // MARK: remove_card

    /// Qui approuve `remove_card` : la carte retirée elle-même (terminal, `removeCard` : « it signs its own departure »),
    /// ou, pour une carte **perdue**, n'importe quel autre signataire du compte, carte ou passkey (le contrat accepte
    /// n'importe lequel ; absent du terminal).
    enum RemovalSigner: Equatable, Sendable {
        case theCardItself
        case anotherCard
    }

    /// Argument de `remove_card(key: BytesN<65>)` : `scBytes(pubBytesFromHex(key.publicKey))`.
    static func removeCardArguments(publicKey: ChipPublicKey) -> [SCValXDR] {
        [.bytes(publicKey.bytes)]
    }

    /// `remove_card` prêt pour l'approbation : l'entrée déclarée du compte et qui peut l'approuver.
    struct PreparedRemoveCard {
        let account: String
        let removedCard: ChipPublicKey
        let signer: RemovalSigner
        let authorization: DeclaredAuthorization
        /// La carte retirée seule (elle-même), ou tous les autres signataires du compte (carte perdue).
        let approvers: Approvers

        var digest: Data { authorization.digest }
    }

    /// Avant l'approbation : cartes et passkeys du compte (la carte doit y être, et ne pas être le dernier signataire :
    /// `LastSigner`), puis l'entrée `remove_card` déclarée. Rien n'est signé ni envoyé.
    func prepareRemoveCard(account: String, card: ChipPublicKey, signer: RemovalSigner) async throws -> PreparedRemoveCard {
        let members = try await accounts.approvers(account: account, source: try config.readAccount())
        let accepted = try Self.removalApprovers(members, card: card, signer: signer)
        let authorization = try await AuthorizedCall.declare(
            try SorobanAuth.contractInvocation(contract: account, function: "remove_card", arguments: Self.removeCardArguments(publicKey: card)),
            authorizer: account, client: client, passphrase: config.passphrase
        )
        return PreparedRemoveCard(account: account, removedCard: card, signer: signer, authorization: authorization, approvers: accepted)
    }

    /// Qui peut approuver `remove_card(card)` : la carte elle-même (G6), ou tous les autres signataires (G7). Refus avant
    /// tout réseau ou tap : carte absente du compte, ou dernier signataire (une passkey compte, comme `LastSigner`).
    static func removalApprovers(_ members: Approvers, card: ChipPublicKey, signer: RemovalSigner) throws -> Approvers {
        guard members.cards.contains(card) else { throw MembershipError.notInAccount }
        let others = Approvers(cards: members.cards.filter { $0 != card }, passkeys: members.passkeys)
        guard !others.cards.isEmpty || !others.passkeys.isEmpty else { throw MembershipError.lastCard }
        switch signer {
        case .theCardItself: return Approvers(cards: [card])
        case .anotherCard: return others
        }
    }

    /// Juste avant le tap : l'autorisation a-t-elle encore 20 ledgers devant elle ? Sinon, la préparer de nouveau.
    func needsRefresh(_ prepared: PreparedRemoveCard) async throws -> Bool {
        SorobanAuth.needsRefresh(expirationLedger: prepared.authorization.expirationLedger, currentLedger: try await client.latestLedger())
    }

    /// Après l'approbation : elle va dans l'entrée (`AuthorizedCall.assembled`, refusée sans rien envoyer si elle ne vient
    /// pas de `approvers`), frais par le compte de frais, envoi. Renvoie le hash.
    func submitRemoveCard(_ prepared: PreparedRemoveCard, signed: Approval, feeSigner: FeeAccount) async throws -> String {
        do {
            let transaction = try await AuthorizedCall.assembled(
                client: client, source: try await client.source(paidBy: feeSigner),
                contract: prepared.account, function: "remove_card",
                arguments: Self.removeCardArguments(publicKey: prepared.removedCard),
                entry: prepared.authorization.entry, approval: signed, approvers: prepared.approvers
            )
            return try await client.refitAndSubmit(transaction, feeSigner: feeSigner)
        } catch let error as StellarError where Self.isLastCardRefusal(error) {
            // Le compte a changé entre la préparation et l'envoi (une autre carte retirée ailleurs).
            throw MembershipError.lastCard
        }
    }

    /// `ChimpAccount::LastCard` (`#303`), ou `LastSigner` (`#504`) sur le code récent du compte.
    static func isLastCardRefusal(_ error: StellarError) -> Bool {
        let text: String
        switch error {
        case .simulationFailed(let detail), .submitFailed(let detail), .rpc(let detail): text = detail
        case .transactionFailed(_, let detail): text = detail
        default: return false
        }
        return text.range(of: #"error\(contract, #(?:303|504)\)|lastcard|lastsigner"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Relectures

    func pocketOwner(_ pocket: String) async throws -> String {
        try await PocketClient(client: client).owner(of: pocket, source: try config.readAccount())
    }

    func hasCard(account: String, publicKey: ChipPublicKey) async throws -> Bool {
        try await accounts.hasCard(account: account, publicKey: publicKey, source: try config.readAccount())
    }
}
