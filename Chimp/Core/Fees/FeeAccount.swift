import CryptoKit
import Synchronization
import Foundation
import Observation
import Security
import stellarsdk

/// Le compte de frais : un compte G par personne, qui paie ses propres transactions. Il remplace le serveur de frais
/// partagé, qu'un inconnu pouvait vider (revue du 2026-12-15) et dont la panne gelait tout le monde.
///
/// **D'où vient la clé.** Ni tirée au hasard, ni sauvegardée par nous : elle se dérive de la passkey du Main. La sortie
/// PRF de la passkey (WebAuthn `prf`, `eval.first = "chimpdao:fee:v1"`) est la graine maîtresse SLIP-10 ed25519, et la clé
/// est celle du chemin SEP-5 `m/44'/148'/0'`, comme le fait Ghostsig (https://ghostsig.dev, `src/schemes.js`), dont les
/// vecteurs servent de témoin. Une passkey synchronisée par le trousseau iCloud donne le même compte sur chaque appareil.
///
/// **Le modèle** vient de Manatee Wallet (Lightsail Network, MIT,
/// https://github.com/lightsail-network/manatee-wallet), dont le « Relay account » paie les frais d'un portefeuille :
/// un petit solde à part, l'excédent renvoyé au compte principal après un temps de calme
/// (`app/src/wallet/real/relay.ts`), un appel à le recharger quand il baisse (`packages/chain/src/wallet/money.ts`).
/// Aucun code n'en est copié ; les seuils sont les nôtres.
///
/// Ce qui est exposé : toute page de `chimpdao.xyz` à qui la personne présente sa passkey peut demander la même sortie
/// PRF. Le solde reste donc petit par construction (`keep`, plus les XLM demandés pour une transaction chère, `FeeTopUp`),
/// et rien d'autre que des frais n'en dépend.
nonisolated enum FeeKey {
    /// L'entrée PRF. La changer changerait tous les comptes de frais : elle est figée.
    static let prfInput = Data("chimpdao:fee:v1".utf8)
    /// SEP-5 : `m/44'/148'/0'`, chaque indice durci.
    static let path: [UInt32] = [44, 148, 0]

    /// La graine ed25519 au chemin SEP-5, SLIP-10 à partir de la sortie PRF (un autre chemin : les vecteurs publiés).
    static func seed(prf: Data, path: [UInt32] = path) -> Data {
        var node = Data(HMAC<SHA512>.authenticationCode(for: prf, using: SymmetricKey(data: Data("ed25519 seed".utf8))))
        for index in path {
            var data = Data([0]) + node.prefix(32)
            withUnsafeBytes(of: (index | 0x8000_0000).bigEndian) { data.append(contentsOf: $0) }
            node = Data(HMAC<SHA512>.authenticationCode(for: data, using: SymmetricKey(data: node.suffix(32))))
        }
        return node.prefix(32)
    }

    static func keyPair(seed: Data) throws -> KeyPair {
        KeyPair(seed: try Seed(bytes: [UInt8](seed)))
    }
}

nonisolated enum FeeAccountError: Error, Equatable, LocalizedError {
    /// Le compte de frais n'existe pas encore sur la chaîne : personne n'y a envoyé d'XLM.
    case notFunded(String)
    /// Le compte n'a aucune passkey : rien dont dériver un compte de frais.
    case needsPasskey
    /// La passkey n'a pas rendu de sortie PRF (gestionnaire de mots de passe qui ne la gère pas).
    case noPRF
    /// La transaction coûterait plus que le plafond de frais (`FeeAccount.cap`). Plusieurs codes expirés à la fois peuvent y
    /// mener, comme une mise à jour dont l'ancien et le nouveau le sont : un paiement fait revenir l'ancien, elle paie le reste.
    case aboveCap(fee: Int64)
    /// La transaction déclare plus de frais que ce que le compte de frais peut payer : `add`, ce qu'il faut y envoyer.
    /// `renews` : elle fait revenir du code ou des données expirés, dont elle paie le loyer.
    case needsMore(String, fee: Int64, add: Int64, renews: Bool)
    /// Aucun Main n'est ouvert sur ce téléphone : personne pour qui payer.
    case noAccount
    /// Le compte de frais existe mais ne peut plus payer une transaction ordinaire (`FeeAccount.oneTransaction`).
    case cannotPay(String)
    /// La destination n'existe pas encore, et l'ouvrir demande plus que ce que le compte de frais peut céder.
    case tooLittleToOpen
    /// Le compte de frais ne tient que sa réserve : il ne paie même pas sa propre fusion.
    case onlyReserve(String)
    /// La destination d'une fusion n'est pas un compte G, ou c'est le compte de frais lui-même.
    case notAnAddress
    case contractAddress
    /// Ce téléphone ne le connaît pas, et aucune passkey du Main n'y est (ou Face ID fermé) : « Set up » le règle.
    case notSetUp
    /// Sa graine est scellée sur ce téléphone, et Face ID (ou le code) n'a pas permis de l'ouvrir.
    case locked

    /// Ce qu'un écran dit d'un échec avant le tap quand il tient au compte de frais : le sien, ou le premier
    /// déverrouillage sur un iPhone sans passkey du Main (`.notHere`). `nil` : autre chose (le réseau).
    static func wording(_ error: Error) -> String? {
        switch error {
        case let error as FeeAccountError: error.localizedDescription
        case let error as PasskeyError where error.fault == .notHere: FeeAccountError.notSetUp.localizedDescription
        default: nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .notFunded(let address):
            "Your fee account has no XLM yet. Send \(FeeAccount.activationXLM) XLM to \(address) to activate it."
        case .needsPasskey:
            "Add a passkey to this account first: your fees are paid from an account it unlocks."
        case .noPRF:
            "This passkey cannot unlock a fee account. Use a passkey saved in iCloud Keychain."
        case .noAccount:
            "No account is open on this phone."
        case .cannotPay(let address):
            "Your fee account has almost nothing left for fees. Send XLM to \(address) from an exchange or another Stellar wallet."
        case .tooLittleToOpen:
            "That address isn't open on Stellar yet, and opening it takes 1 XLM more than this fee account can spare. Use a wallet that already holds XLM."
        case .locked:
            "Unlock ChimpDAO with Face ID or your iPhone passcode to use your fee account."
        case .notSetUp:
            "Set up your fee account first, from the Wallet."
        case .notAnAddress:
            "That isn't a Stellar wallet address. It starts with G and has 56 characters."
        case .contractAddress:
            "That's a contract address, like your Main. Closing needs a classic wallet address (G…)."
        case .onlyReserve(let address):
            "This fee account holds only the 1 XLM the network locks, which can't pay to move itself. Send 0.01 XLM to \(address), then try again."
        case .aboveCap(let fee):
            "This transaction would cost \(FeeAccount.xlm(fee)) XLM in fees, above the \(FeeAccount.xlm(FeeAccount.cap)) XLM limit. Make a small payment from your Main first, or try again later."
        case .needsMore(let address, let fee, let add, let renews):
            "\(renews ? "Something this needs has expired on Stellar, and renewing it" : "This") costs up to \(FeeAccount.wholeXLM(fee)) XLM in network fees, more than your fee account can pay. Send \(FeeAccount.wholeXLM(add)) XLM to \(address) from an exchange or another wallet, then try again."
        }
    }
}

/// Un problème d'avant tout tap (ajout ou retrait d'une carte, mise à jour) : la phrase du compte de frais s'il en est
/// la cause, sinon le réseau.
protocol PreparingProblem {
    associatedtype Kind: PreparingProblemKind
    init(kind: Kind, technicalDetails: String)
}

nonisolated protocol PreparingProblemKind {
    static var network: Self { get }
    static func feeAccount(_ wording: String) -> Self
}

extension PreparingProblem {
    init(preparing error: Error) {
        self.init(kind: FeeAccountError.wording(error).map { Kind.feeAccount($0) } ?? .network, technicalDetails: error.technicalDetails)
    }
}

/// Le compte de frais déverrouillé : il est la source de chaque transaction envoyée et la seule signature d'enveloppe.
nonisolated struct FeeAccount: Sendable {
    let keyPair: KeyPair

    init(keyPair: KeyPair) { self.keyPair = keyPair }

    init(seed: Data) throws { keyPair = try FeeKey.keyPair(seed: seed) }

    var address: String { keyPair.accountId }

    /// Le plafond de frais d'une transaction, en stroops : au-delà, rien n'est signé. D'ordinaire elle en déclare 0,3 XLM au
    /// plus (`oneTransaction`). Mais le code d'un Main ou du wallet d'une carte expire au bout de quelques mois, même s'il
    /// sert, et la première transaction qui en a besoin en paie le retour, pour tout le monde. Aux prix de mainnet du
    /// 2026-12-24, elle déclare 28 XLM pour un Main, 13 pour une carte, 43 pour une mise à jour depuis le premier code ; ces
    /// prix montent dès que le réseau stocke 20 % de plus. Ce sont les XLM de la personne : elle paie ce qu'il faut (décision
    /// du 2026-12-23).
    static let cap: Int64 = 500_000_000
    /// Ce qu'on demande d'envoyer pour l'activer, et le solde au-dessus duquel l'excédent part vers le Main.
    static let activationXLM = 5
    static let keep: Int64 = 50_000_000
    /// On ne renvoie pas moins d'un XLM : chaque renvoi coûte lui-même des frais.
    static let sweepAtLeast: Int64 = 10_000_000
    /// Le compte doit être resté inchangé pendant ce nombre de ledgers (~2 min) avant un renvoi : un dépôt en plusieurs
    /// fois, ou une transaction en cours, n'est pas interrompu (le `relayWait` de Manatee).
    static let quietLedgers = 24
    /// En dessous de ce solde disponible, l'app propose de recharger depuis le Main.
    static let lowSpendable: Int64 = 15_000_000
    /// Le solde disponible à partir duquel un compte de frais tout neuf est utilisé : une naissance en coûte ~0,3.
    static let readySpendable: Int64 = 10_000_000
    /// Ce qu'une transaction de l'app peut déclarer : le réseau exige le plafond de frais déclaré, pas ce qui sera
    /// prélevé. Relevé sur mainnet (2026-12-16, 27 transactions) : 0,03 XLM d'ordinaire, 0,11 au 9e décile, 0,28 au plus,
    /// pour une naissance, qui n'est pas contrôlée ici (elle attend `readySpendable`). On garde ce plus haut comme marge :
    /// les mises à jour, plus lourdes qu'un paiement, n'ont pas été relevées à part, et en dessous une carte signerait
    /// pour une transaction qui peut échouer à l'envoi. La recharge depuis le Main, elle-même une transaction, n'est
    /// alors plus proposée, mais le bandeau « bas » la propose dès `lowSpendable`, bien avant.
    static let oneTransaction: Int64 = 3_000_000
    /// L'enchère par opération d'une transaction classique (pas de Soroban) : 0,001 XLM, cent fois le minimum.
    static let classicOperationFee: UInt32 = 10_000
    static let baseReserve: Int64 = 5_000_000
    /// Le solde minimum d'un compte G sans entrée : ce que coûte d'ouvrir une adresse, et ce que le compte de frais garde.
    static let openingBalance: Int64 = 2 * baseReserve

    static func xlm(_ stroops: Int64) -> String { "\(Decimal(stroops) / 10_000_000)" }
    /// Des frais à payer, arrondis au-dessus : un montant à envoyer se tape sans décimales.
    static func wholeXLM(_ stroops: Int64) -> Int64 { (stroops + 9_999_999) / 10_000_000 }

    /// Signe une copie de l'enveloppe, après avoir vérifié qu'elle part de ce compte et qu'elle ne coûte pas plus que le
    /// plafond. Une copie : le SDK ajoute chaque signature à la transaction qu'on lui donne, et celle de l'appelant reste
    /// telle qu'il l'a assemblée.
    func sign(_ transaction: Transaction, network: Network) throws -> Transaction {
        guard transaction.sourceAccount.keyPair.accountId == address else {
            throw StellarError.invalidResponse("the transaction is not paid by this fee account")
        }
        guard Int64(transaction.fee) <= Self.cap else { throw FeeAccountError.aboveCap(fee: Int64(transaction.fee)) }
        let signed = try Transaction(envelopeXdr: transaction.encodedEnvelope())
        try signed.sign(keyPair: keyPair, network: network)
        return signed
    }
}

/// Le compte de frais vu de la chaîne : son solde, sa réserve, et depuis quand il n'a pas bougé.
nonisolated struct FeeAccountState: Equatable, Sendable {
    let address: String
    let sequence: Int64
    let balance: Int64
    let subentries: UInt32
    let lastModifiedLedger: Int

    var spendable: Int64 { balance - FeeAccount.openingBalance - Int64(subentries) * FeeAccount.baseReserve }
    var isLow: Bool { spendable < FeeAccount.lowSpendable }
    /// Assez pour commencer : un dépôt de 1 XLM crée le compte sans rien à dépenser, et la naissance échouerait.
    var isReady: Bool { spendable >= FeeAccount.readySpendable }
    var canPay: Bool { spendable >= FeeAccount.oneTransaction }
    /// Assez pour payer sa propre fusion (une opération classique) : sinon il ne tient que sa réserve.
    var canMerge: Bool { spendable >= Int64(FeeAccount.classicOperationFee) }
    /// Ce qu'une recharge depuis le Main envoie : de quoi revenir à `keep`.
    var refill: Int64 { max(0, FeeAccount.keep - balance) }

    /// L'excédent à renvoyer au Main, ou `nil` s'il n'y a rien à faire (trop peu, le compte vient de bouger, ou une
    /// transaction attend ces XLM).
    func sweep(latestLedger: Int) -> Int64? {
        let excess = balance - FeeAccount.keep
        guard excess >= FeeAccount.sweepAtLeast, latestLedger - lastModifiedLedger >= FeeAccount.quietLedgers,
              !FeeTopUp.isExpected(on: address) else { return nil }
        return excess
    }
}

/// Qui paie pour un Main : `FeeAccounts.payer(for:)` dans l'app, un compte de frais déjà financé dans les tests.
typealias FeePayer = @MainActor (String) async throws -> FeeAccount

/// Trouver le compte de frais d'un Main : le trousseau d'abord, sinon une passkey du Main, une fois.
struct FeeAccounts {
    let config: ChimpNetworkConfig
    let authenticator: any PasskeyAuthenticator

    /// Les Mains dont aucune passkey listée n'a déverrouillé de compte de frais ici (la personne a choisi d'en créer une) :
    /// l'ajout ne redemande pas la même feuille. En mémoire seulement.
    @MainActor static var unlockFailed: Set<String> = []

    /// Tout le compte de frais part vers un portefeuille de la personne (`mergeFeeAccount`), et ce téléphone oublie sa
    /// graine si c'est celle qu'il garde pour `main` : elle ne déverrouillerait plus qu'un compte disparu. « Set up »
    /// en refait un, à financer. Un compte déjà fondu (un essai dont la confirmation s'est perdue) est fermé de même ;
    /// une fusion qui échoue, elle, garde la graine.
    func close(_ fee: FeeAccount, of main: String, into destination: String) async throws {
        try await SorobanClient(config: config).mergeFeeAccount(fee, into: destination.trimmingCharacters(in: .whitespacesAndNewlines))
        if knownAddress(for: main) == fee.address { FeeKeyVault.shared.forget(main) }
    }

    /// L'adresse du compte de frais que ce téléphone garde pour `main`, sans rien ouvrir ni demander.
    func knownAddress(for main: String) -> String? { FeeKeyStore.address(for: main) }

    /// Le compte de frais que ce téléphone garde pour `main`, ouvert (`FeeKeyVault`) : attend le déverrouillage de l'app
    /// si elle est verrouillée ; `nil` s'il n'y en a pas ici.
    func known(for main: String) async throws -> FeeAccount? {
        try await FeeKeyVault.shared.seed(for: main).map { try FeeAccount(seed: $0) }
    }

    /// Déjà ouvert dans cette session, sans rien attendre ni demander.
    func opened(for main: String) -> FeeAccount? {
        FeeKeyVault.shared.seeds[main].flatMap { try? FeeAccount(seed: $0) }
    }

    /// Le compte de frais de `main`, déverrouillé. La première fois sur ce téléphone, la personne présente une des
    /// passkeys que la **chaîne** liste pour ce Main, si l'une d'elles est **sur ce téléphone** : sinon `.notHere` aussitôt,
    /// sans la feuille « un appareil proche », où rien ne propose d'en créer une. La suite est alors d'en créer une ici.
    @MainActor
    func payer(for main: String) async throws -> FeeAccount {
        if let known = try await known(for: main) { return known }
        let assertion = try await unlock(main, onlyHere: true).assertion
        return try remember(prf: assertion.prfOutput, credential: assertion.credentialID, for: main)
    }

    /// Une passkey que la chaîne liste pour `main`, parmi celles que `allowed` retient, déverrouille son compte de
    /// frais, sans qu'on le garde. `onlyHere` : voir `PasskeyAuthenticator.assertion`.
    @MainActor
    func unlock(
        _ main: String, onlyHere: Bool = false, where allowed: (PasskeySigner) -> Bool = { _ in true }
    ) async throws -> (fee: FeeAccount, assertion: PasskeyAssertion) {
        let client = SorobanClient(config: config)
        let passkeys = try await ChimpAccountClient(client: client, config: config).passkeys(account: main, source: try config.readAccount())
            .filter(allowed)
        guard !passkeys.isEmpty else { throw FeeAccountError.needsPasskey }
        let assertion = try await authenticator.assertion(
            challenge: SorobanAuth.randomBytes(count: 32), allowedCredentialIDs: passkeys.map(\.credentialID), prf: FeeKey.prfInput,
            onlyHere: onlyHere
        )
        return (try derive(prf: assertion.prfOutput), assertion)
    }

    /// Dérive, garde et rend le compte de frais d'une sortie PRF.
    func remember(prf: Data?, credential: Data, for main: String) throws -> FeeAccount {
        guard let prf else { throw FeeAccountError.noPRF }
        let seed = FeeKey.seed(prf: prf)
        try FeeKeyVault.shared.save(seed: seed, credential: credential, for: main)
        return try FeeAccount(seed: seed)
    }

    /// La sortie PRF de cette passkey-là : celle de sa création, sinon demandée à elle (Face ID). Certains authentificateurs
    /// ne la rendent qu'à une assertion (Ghostsig fait de même), et un téléphone restauré n'a plus sa graine.
    @MainActor
    func prf(of credential: Data, created: Data? = nil) async throws -> Data {
        if let created { return created }
        let assertion = try await authenticator.assertion(
            challenge: SorobanAuth.randomBytes(count: 32), allowedCredentialIDs: [credential], prf: FeeKey.prfInput
        )
        guard let prf = assertion.prfOutput else { throw FeeAccountError.noPRF }
        return prf
    }

    /// Le compte de frais d'une sortie PRF, sans le garder.
    func derive(prf: Data?) throws -> FeeAccount {
        guard let prf else { throw FeeAccountError.noPRF }
        return try FeeAccount(seed: FeeKey.seed(prf: prf))
    }

    static func live(_ config: ChimpNetworkConfig) -> FeeAccounts {
        FeeAccounts(config: config, authenticator: SystemPasskeyAuthenticator())
    }
}

/// Dernier état lu par `waitForFunds`, pour que l'écran d'attente dise ce qui est arrivé (« Received 2 of 5 XLM »)
/// sans une seconde lecture du réseau.
@MainActor @Observable
final class FeeFundingProgress {
    static let shared = FeeFundingProgress()
    var states: [String: FeeAccountState] = [:]
}

extension SorobanClient {
    /// L'état du compte de frais, `nil` s'il n'existe pas encore.
    func feeAccountState(_ address: String) async throws -> FeeAccountState? {
        let key = LedgerKeyXDR.account(LedgerKeyAccountXDR(accountID: try KeyPair(accountId: address).publicKey))
        let encoded = try key.base64Key
        guard let entry = try await ledgerEntries([encoded]).first else { return nil }
        guard case .account(let account)? = entry.valueXdr else { throw StellarError.invalidResponse("fee account entry is not an account") }
        return FeeAccountState(
            address: address, sequence: account.sequenceNumber, balance: account.balance, subentries: account.numSubEntries, lastModifiedLedger: entry.lastModifiedLedgerSeq
        )
    }

    /// Attend que le compte de frais puisse servir (`isReady`). Sur testnet, friendbot l'ouvre (demandé une fois, sans retenir l'attente) ;
    /// sur mainnet, la personne y envoie des XLM, souvent l'app quittée : une lecture ratée compte pour « pas encore ».
    /// Seule l'annulation de la tâche arrête l'attente.
    func waitForFunds(_ address: String, every poll: Duration = .seconds(5)) async throws {
        if let request = config.friendbotRequest(for: address) {
            Task { _ = try? await URLSession.shared.data(for: request) }
        }
        await MainActor.run { FeeFundingProgress.shared.states[address] = nil }
        while true {
            try await Task.sleep(for: poll)
            guard let state = try? await feeAccountState(address) else { continue }
            await MainActor.run { FeeFundingProgress.shared.states[address] = state }
            if state.isReady { return }
        }
    }

    /// **Avant** de faire signer : le compte de frais existe et peut payer une transaction. Sans lui, une carte
    /// signerait pour rien. Un compte qui n'existe pas est un compte à financer, pas une panne.
    func checkCanPay(_ fee: FeeAccount) async throws {
        guard let state = try await feeAccountState(fee.address) else { throw FeeAccountError.notFunded(fee.address) }
        guard state.canPay else { throw FeeAccountError.cannotPay(fee.address) }
    }

    /// La source d'une transaction payée par `fee`, à sa séquence du moment. Attend la fin d'un renvoi au Main en cours,
    /// et note l'usage pour qu'aucun renvoi ne parte pendant cette transaction.
    func source(paidBy fee: FeeAccount) async throws -> Account {
        try await FeeSubmitGate.use()
        guard let state = try await feeAccountState(fee.address) else { throw FeeAccountError.notFunded(fee.address) }
        return try Account(accountId: fee.address, sequenceNumber: state.sequence)
    }

    /// L'enveloppe signée par le compte de frais, s'il a de quoi la payer : le réseau exige les frais **déclarés**, et le
    /// refuserait sans dire ce qui manque. Sinon rien ne part, et l'erreur dit combien envoyer : de quoi la payer et revenir à
    /// `keep`, ce qui laisse 4 XLM de marge si le prix du réseau monte d'ici là.
    func signed(_ transaction: Transaction, paidBy fee: FeeAccount) async throws -> Transaction {
        let signed = try fee.sign(transaction, network: network)
        guard let state = try await feeAccountState(fee.address) else { throw FeeAccountError.notFunded(fee.address) }
        let declared = Int64(transaction.fee)
        guard declared > state.spendable else { return signed }
        FeeTopUp.expect(on: fee.address)
        var renews = false
        if case .sorobanTransactionData(let data) = transaction.transactionXDR.ext, case .resourceExt(let ext) = data.ext {
            renews = !ext.archivedSorobanEntries.isEmpty
        }
        throw FeeAccountError.needsMore(fee.address, fee: declared, add: declared + FeeAccount.keep - state.balance, renews: renews)
    }

    /// Renvoie au Main ce qui dépasse `keep`, si le compte est resté calme assez longtemps et qu'aucune transaction de
    /// l'app ne l'utilise. Rend le hash, ou `nil`.
    func sweep(_ fee: FeeAccount, to main: String) async throws -> String? {
        guard FeeSubmitGate.beginSweep() else { return nil }
        defer { FeeSubmitGate.endSweep() }
        guard let state = try await feeAccountState(fee.address),
              let amount = state.sweep(latestLedger: Int(try await latestLedger())) else { return nil }
        return try await moveToMain(fee, units: amount, main: main)
    }

    /// Tout ce que tient le compte de frais part vers `destination` (un compte G), et le compte de frais disparaît : la
    /// réserve aussi, rien ne reste en route. Une destination qui n'existe pas encore est ouverte au passage. Sert à
    /// rendre les XLM d'une création jamais finie, à fermer le compte de frais (Settings), et à le passer à une autre
    /// passkey avant qu'on retire la sienne. Jamais vers une plateforme d'échange : beaucoup ne créditent pas une fusion.
    /// Un compte de frais qui n'existe plus est déjà fondu (un essai dont la confirmation s'est perdue a abouti) : rien à
    /// envoyer. Seule une lecture qui le dit absent compte ; une lecture ratée remonte.
    func mergeFeeAccount(_ fee: FeeAccount, into destination: String) async throws {
        if destination.hasPrefix("C") { throw FeeAccountError.contractAddress }
        guard (try? KeyPair(accountId: destination)) != nil, destination != fee.address else { throw FeeAccountError.notAnAddress }
        guard let state = try await feeAccountState(fee.address) else { return }
        // Une transaction classique coûte ce qu'elle déclare, `classicOperationFee` par opération, pris sur ce qui
        // dépasse la réserve ; pas le plancher des transactions Soroban (`oneTransaction`).
        guard state.canMerge else { throw FeeAccountError.onlyReserve(fee.address) }
        let operationFee = Int64(FeeAccount.classicOperationFee)
        var operations: [stellarsdk.Operation] = []
        if try await feeAccountState(destination) == nil {
            // Ouvrir la destination prend son solde minimum, en plus de la réserve que le compte de frais garde jusqu'à la fusion.
            guard state.spendable >= FeeAccount.openingBalance + 2 * operationFee else { throw FeeAccountError.tooLittleToOpen }
            operations.append(try CreateAccountOperation(
                sourceAccountId: nil, destinationAccountId: destination, startBalance: Decimal(FeeAccount.openingBalance) / 10_000_000
            ))
        }
        operations.append(try AccountMergeOperation(destinationAccountId: destination, sourceAccountId: nil))
        let transaction = try Transaction(
            sourceAccount: try await source(paidBy: fee), operations: operations,
            memo: Memo.none, maxOperationFee: FeeAccount.classicOperationFee
        )
        _ = try await submitAndWait(try fee.sign(transaction, network: network))
    }

    /// `transfer` d'XLM du compte de frais vers le Main, par le SAC natif : le compte de frais est la source, donc son
    /// autorisation est celle de la source (aucune entrée à signer à part). `nil` s'il coûtait plus que le moins qu'il rend :
    /// au-delà de 4 XLM de frais, le virement ne passerait même plus, et chaque rafraîchissement en brûlerait.
    func moveToMain(_ fee: FeeAccount, units: Int64, main: String) async throws -> String? {
        let xlm = try SACClient.contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: network)
        guard let state = try await feeAccountState(fee.address) else { throw FeeAccountError.notFunded(fee.address) }
        let transaction = try contractCall(
            source: try Account(accountId: fee.address, sequenceNumber: state.sequence), contract: xlm, function: "transfer",
            arguments: try SACClient.transferArguments(from: fee.address, to: main, units: UInt64(units))
        )
        try assemble(transaction, with: try await simulate(transaction))
        guard Int64(transaction.fee) <= FeeAccount.sweepAtLeast else { return nil }
        return try await submitAndWait(try fee.sign(transaction, network: network))
    }
}

/// Les XLM que l'app vient de demander pour un compte de frais (`needsMore`) y restent : renvoyés au Main, ils manqueraient à
/// la transaction qui les attend, et un Main dont le code a expiré ne les rendrait qu'une fois ce code payé. Gardé sur le
/// téléphone, un mois : la personne quitte l'app pour les acheter.
nonisolated enum FeeTopUp {
    static func expect(on address: String) {
        UserDefaults.standard.set(Date.now.addingTimeInterval(30 * 24 * 3600), forKey: key(address))
    }

    static func isExpected(on address: String) -> Bool {
        (UserDefaults.standard.object(forKey: key(address)) as? Date).map { $0 > .now } ?? false
    }

    private static func key(_ address: String) -> String { "feeTopUp.\(address)" }
}

/// Un renvoi et une transaction de l'app partagent le numéro de séquence du compte de frais : ils ne se croisent pas.
/// Une transaction attend la fin d'un renvoi ; un renvoi ne part pas moins de deux minutes après la dernière
/// transaction préparée (le temps de la signer et de l'envoyer).
enum FeeSubmitGate {
    private static let state = Mutex((lastUse: ContinuousClock.Instant?.none, sweeping: false))
    private static let settle: Duration = .seconds(120)

    static func use() async throws {
        while state.withLock({ $0.lastUse = .now; return $0.sweeping }) { try await Task.sleep(for: .milliseconds(250)) }
    }

    static func beginSweep() -> Bool {
        state.withLock {
            guard !$0.sweeping, $0.lastUse.map({ .now - $0 > settle }) ?? true else { return false }
            $0.sweeping = true
            return true
        }
    }

    static func endSweep() { state.withLock { $0.sweeping = false } }
}
