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
/// PRF. Le solde reste donc petit par construction (`keep`), et rien d'autre que des frais n'en dépend.
enum FeeKey {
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

enum FeeAccountError: Error, Equatable, LocalizedError {
    /// Le compte de frais n'existe pas encore sur la chaîne : personne n'y a envoyé d'XLM.
    case notFunded(String)
    /// Le compte n'a aucune passkey : rien dont dériver un compte de frais.
    case needsPasskey
    /// La passkey n'a pas rendu de sortie PRF (gestionnaire de mots de passe qui ne la gère pas).
    case noPRF
    /// La transaction coûterait plus que le plafond de frais.
    case aboveCap(fee: Int64, cap: Int64)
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
        case .notSetUp:
            "Set up your fee account first, from the Wallet."
        case .notAnAddress:
            "That isn't a Stellar wallet address. It starts with G and has 56 characters."
        case .contractAddress:
            "That's a contract address, like your Main. Closing needs a classic wallet address (G…)."
        case .onlyReserve(let address):
            "This fee account holds only the 1 XLM the network locks, which can't pay to move itself. Send 0.01 XLM to \(address), then try again."
        case .aboveCap(let fee, let cap):
            "This transaction would cost \(FeeAccount.xlm(fee)) XLM in fees, above the \(FeeAccount.xlm(cap)) XLM limit. Try again later."
        }
    }
}

/// Le compte de frais déverrouillé : il est la source de chaque transaction envoyée et la seule signature d'enveloppe.
struct FeeAccount: Sendable {
    let keyPair: KeyPair
    /// Le plafond de frais d'une transaction, en stroops. Sur mainnet, la plus chère relevée (une naissance) a coûté
    /// 0,28 XLM ; restaurer un contrat archivé coûte davantage. Le testnet, plus encombré, a vu 6 XLM pour une naissance.
    let cap: Int64

    init(keyPair: KeyPair, network: StellarNetwork) {
        self.keyPair = keyPair
        cap = network == .mainnet ? 30_000_000 : 100_000_000
    }

    var address: String { keyPair.accountId }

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

    /// Signe une copie de l'enveloppe, après avoir vérifié qu'elle part de ce compte et qu'elle ne coûte pas plus que le
    /// plafond. Une copie : le SDK ajoute chaque signature à la transaction qu'on lui donne, et celle de l'appelant reste
    /// telle qu'il l'a assemblée.
    func sign(_ transaction: Transaction, network: Network) throws -> Transaction {
        guard transaction.sourceAccount.keyPair.accountId == address else {
            throw StellarError.invalidResponse("the transaction is not paid by this fee account")
        }
        guard Int64(transaction.fee) <= cap else { throw FeeAccountError.aboveCap(fee: Int64(transaction.fee), cap: cap) }
        let signed = try Transaction(envelopeXdr: transaction.encodedEnvelope())
        try signed.sign(keyPair: keyPair, network: network)
        return signed
    }
}

/// Le compte de frais vu de la chaîne : son solde, sa réserve, et depuis quand il n'a pas bougé.
struct FeeAccountState: Equatable, Sendable {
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

    /// L'excédent à renvoyer au Main, ou `nil` s'il n'y a rien à faire (trop peu, ou le compte vient de bouger).
    func sweep(latestLedger: Int) -> Int64? {
        let excess = balance - FeeAccount.keep
        guard excess >= FeeAccount.sweepAtLeast, latestLedger - lastModifiedLedger >= FeeAccount.quietLedgers else { return nil }
        return excess
    }
}

/// La graine de chaque compte de frais, gardée dans le trousseau de **ce** téléphone (jamais synchronisée), sous
/// l'adresse du Main qu'elle sert. Elle évite de redemander la passkey à chaque paiement fait avec une carte. Un autre
/// téléphone la redérive de la passkey, une fois.
enum FeeKeyStore {
    static let service = "com.consulting-manao.chimp.fee"

    private static func query(_ main: String?) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrSynchronizable: kCFBooleanFalse as Any]
        if let main { query[kSecAttrAccount] = main }
        return query
    }

    /// `credential` : la passkey dont la graine vient. Retirer cette passkey du Main, c'est perdre ce compte de frais
    /// partout ailleurs que sur ce téléphone ; le retrait le dit (`PasskeyChangeModel.feeAtRisk`).
    /// Remplace en place : un ajout raté après un effacement laisserait le téléphone sans graine.
    static func save(seed: Data, credential: Data, for main: String) throws {
        let values: [CFString: Any] = [
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly, kSecAttrGeneric: credential, kSecValueData: seed,
        ]
        var status = SecItemUpdate(query(main) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(main).merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StellarError.invalidResponse("keychain error \(status)") }
    }

    static func seed(for main: String) -> Data? {
        var query = query(main)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data, data.count == 32 else {
            return nil
        }
        return data
    }

    /// La passkey dont vient la graine de `main`. `nil` pour une graine gardée avant qu'on la note.
    static func credential(for main: String) -> Data? {
        var query = query(main)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return (result as? [String: Any])?[kSecAttrGeneric as String] as? Data
    }

    static func forget(_ main: String) {
        SecItemDelete(query(main) as CFDictionary)
    }

    /// Effacer le téléphone efface aussi les clés de frais : la passkey les redonne.
    static func eraseAll() {
        SecItemDelete(query(nil) as CFDictionary)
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
    /// en refait un, à financer.
    func close(_ fee: FeeAccount, of main: String, into destination: String) async throws {
        _ = try await SorobanClient(config: config).mergeFeeAccount(fee, into: destination.trimmingCharacters(in: .whitespacesAndNewlines))
        if known(for: main)?.address == fee.address { FeeKeyStore.forget(main) }
    }

    /// Le compte de frais déjà connu de ce téléphone, sans rien demander.
    func known(for main: String) -> FeeAccount? {
        guard let seed = FeeKeyStore.seed(for: main), let keyPair = try? FeeKey.keyPair(seed: seed) else { return nil }
        return FeeAccount(keyPair: keyPair, network: config.network)
    }

    /// Le compte de frais de `main`, déverrouillé. La première fois sur ce téléphone, la personne présente une des
    /// passkeys que la **chaîne** liste pour ce Main, si l'une d'elles est **sur ce téléphone** : sinon `.notHere` aussitôt,
    /// sans la feuille « un appareil proche », où rien ne propose d'en créer une. La suite est alors d'en créer une ici.
    @MainActor
    func payer(for main: String) async throws -> FeeAccount {
        if let known = known(for: main) { return known }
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
            challenge: PasskeyAccountBirth.randomSalt(), allowedCredentialIDs: passkeys.map(\.credentialID), prf: FeeKey.prfInput,
            onlyHere: onlyHere
        )
        return (try derive(prf: assertion.prfOutput), assertion)
    }

    /// Dérive, garde et rend le compte de frais d'une sortie PRF.
    func remember(prf: Data?, credential: Data, for main: String) throws -> FeeAccount {
        guard let prf else { throw FeeAccountError.noPRF }
        let seed = FeeKey.seed(prf: prf)
        try FeeKeyStore.save(seed: seed, credential: credential, for: main)
        return FeeAccount(keyPair: try FeeKey.keyPair(seed: seed), network: config.network)
    }

    /// Le compte de frais d'une sortie PRF, sans le garder.
    func derive(prf: Data?) throws -> FeeAccount {
        guard let prf else { throw FeeAccountError.noPRF }
        return FeeAccount(keyPair: try FeeKey.keyPair(seed: FeeKey.seed(prf: prf)), network: config.network)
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
        guard let encoded = key.xdrEncoded else { throw StellarError.invalidResponse("could not encode ledger key") }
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
            Task.detached { _ = try? await URLSession.shared.data(for: request) }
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
    func mergeFeeAccount(_ fee: FeeAccount, into destination: String) async throws -> String {
        if destination.hasPrefix("C") { throw FeeAccountError.contractAddress }
        guard (try? KeyPair(accountId: destination)) != nil, destination != fee.address else { throw FeeAccountError.notAnAddress }
        guard let state = try await feeAccountState(fee.address) else { throw FeeAccountError.notFunded(fee.address) }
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
        return try await submitAndWait(try fee.sign(transaction, network: network))
    }

    /// `transfer` d'XLM du compte de frais vers le Main, par le SAC natif : le compte de frais est la source, donc son
    /// autorisation est celle de la source (aucune entrée à signer à part).
    func moveToMain(_ fee: FeeAccount, units: Int64, main: String) async throws -> String {
        let xlm = try SACClient.contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: network)
        guard let state = try await feeAccountState(fee.address) else { throw FeeAccountError.notFunded(fee.address) }
        let transaction = try contractCall(
            source: try Account(accountId: fee.address, sequenceNumber: state.sequence), contract: xlm, function: "transfer",
            arguments: try SACClient.transferArguments(from: fee.address, to: main, units: UInt64(units))
        )
        return try await prepareAndSubmit(transaction, fee: fee)
    }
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
