import Foundation
import LocalAuthentication
import Observation
import Security
import stellarsdk

/// La graine de chaque compte de frais, gardée sur **ce** téléphone (jamais synchronisée), sous l'adresse du Main qu'elle
/// sert. Un autre téléphone la redérive de la passkey, une fois.
///
/// **Scellée par la Secure Enclave.** L'enclave ne garde pas de données : elle garde une clé P-256 qui n'en sort jamais,
/// utilisable seulement après Face ID ou le code de l'iPhone (`.userPresence`). La graine est chiffrée avec cette clé
/// (ECIES), et seul le chiffré va dans le trousseau, avec l'adresse G du compte de frais en clair (`kSecAttrLabel`) pour
/// ce qui n'a besoin que de l'adresse (Recevoir, l'état du compte). Chiffrer ne demande que la clé publique : garder une
/// graine ne demande rien. L'ouvrir passe par le Face ID du verrou de l'app (`FeeKeyVault`).
///
/// Ce qui reste exposé : la graine en mémoire pendant que l'app est ouverte, comme dans tout portefeuille ; et une page
/// de `chimpdao.xyz` à qui la personne présente sa passkey (voir `FeeKey`). Le solde reste petit par construction.
///
/// **Sans code sur l'iPhone**, l'enclave ne crée pas de clé : la graine est gardée comme avant (en clair dans le
/// trousseau, `WhenUnlockedThisDeviceOnly`), et scellée au premier déverrouillage une fois un code mis.
/// **Code retiré** : iOS efface la clé de l'enclave ; les chiffrés ne s'ouvrent plus, ils sont oubliés, et la passkey
/// redonne la graine. Une graine dont la passkey a été retirée du Main est alors perdue avec ce qu'elle tient (au plus
/// `FeeAccount.keep`).
///
/// Le simulateur n'a pas d'enclave : la clé y est une clé P-256 ordinaire du trousseau, sans contrôle d'accès. Les tests
/// y vérifient le chiffrement, pas Face ID.
nonisolated enum FeeKeyStore {
    static let service = "com.consulting-manao.chimp.fee"
    private static let wrapTag = Data("com.consulting-manao.chimp.fee.wrap".utf8)
    private static let algorithm = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM
    /// Chercher puis créer la clé de l'enclave d'un seul tenant : deux créations à la fois feraient deux clés au même tag.
    private static let keyLock = NSLock()

    /// La clé de l'enclave n'existe plus (code de l'iPhone retiré, téléphone restauré) : les chiffrés sont perdus.
    struct KeyGone: Error {}

    /// Une entrée du trousseau. `address` : celle d'une graine scellée ; `nil` pour une graine en clair (gardée par une
    /// version d'avant, ou sur un iPhone sans code).
    struct Item {
        let main: String
        let data: Data
        let address: String?
        let credential: Data?

        var isSealed: Bool { address != nil }
    }

    private static func query(_ main: String?) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrSynchronizable: kCFBooleanFalse as Any]
        if let main { query[kSecAttrAccount] = main }
        return query
    }

    static func item(_ main: String) -> Item? {
        var query = query(main)
        query[kSecReturnData] = true
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let found = result as? [String: Any],
              let data = found[kSecValueData as String] as? Data else { return nil }
        let label = (found[kSecAttrLabel as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard label != nil || data.count == 32 else { return nil }
        return Item(main: main, data: data, address: label, credential: found[kSecAttrGeneric as String] as? Data)
    }

    /// Les Mains dont ce téléphone garde une graine (lecture des attributs seulement).
    static func mains() -> [String] {
        var query = query(nil)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let found = result as? [[String: Any]] else { return [] }
        return found.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    /// L'adresse du compte de frais de `main`, sans rien ouvrir.
    static func address(for main: String) -> String? {
        guard let item = item(main) else { return nil }
        return item.address ?? (try? FeeKey.keyPair(seed: item.data).accountId)
    }

    /// Garde la graine, scellée si l'iPhone a un code, en clair sinon. Remplace en place : un ajout raté après un
    /// effacement laisserait le téléphone sans graine.
    static func save(seed: Data, credential: Data, for main: String) throws {
        let sealed = try? seal(seed)
        try write(main, values: [
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly, kSecAttrGeneric: credential,
            kSecValueData: sealed ?? seed, kSecAttrLabel: sealed == nil ? "" : try FeeKey.keyPair(seed: seed).accountId,
        ])
    }

    /// Scelle en place une graine gardée en clair, une fois vérifié que le chiffré se rouvre avec `context` (le Face ID
    /// du déverrouillage) : sinon elle reste comme elle est.
    private static func seal(_ item: Item, context: LAContext?) {
        guard !item.isSealed, let sealed = try? seal(item.data), (try? open(sealed, context: context)) == item.data,
              let address = try? FeeKey.keyPair(seed: item.data).accountId else { return }
        try? write(item.main, values: [kSecValueData: sealed, kSecAttrLabel: address])
    }

    private static func write(_ main: String, values: [CFString: Any]) throws {
        var status = SecItemUpdate(query(main) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(main).merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StellarError.invalidResponse("keychain error \(status)") }
    }

    private static func seal(_ seed: Data) throws -> Data {
        guard let key = try wrapKey(context: nil, create: true), let publicKey = SecKeyCopyPublicKey(key) else { throw KeyGone() }
        var error: Unmanaged<CFError>?
        guard let sealed = SecKeyCreateEncryptedData(publicKey, algorithm, seed as CFData, &error) as Data? else {
            throw error!.takeRetainedValue() as Error
        }
        return sealed
    }

    /// Rouvre un chiffré. `context` : un Face ID déjà réussi (pas de seconde fenêtre) ; `nil` : iOS demande Face ID.
    /// `KeyGone` seulement quand la clé de l'enclave est introuvable ; toute autre erreur (annulé, refusé) la laisse.
    static func open(_ sealed: Data, context: LAContext?) throws -> Data {
        guard let key = try wrapKey(context: context, create: false) else { throw KeyGone() }
        var error: Unmanaged<CFError>?
        guard let seed = SecKeyCreateDecryptedData(key, algorithm, sealed as CFData, &error) as Data?, seed.count == 32 else {
            throw error.map { $0.takeRetainedValue() as Error } ?? FeeAccountError.locked
        }
        return seed
    }

    /// La clé de l'enclave, créée seulement si elle est **introuvable** : une seconde clé au même tag rendrait les
    /// chiffrés de la première impossibles à rouvrir.
    private static func wrapKey(context: LAContext?, create: Bool) throws -> SecKey? {
        keyLock.lock()
        defer { keyLock.unlock() }
        var query: [CFString: Any] = [
            kSecClass: kSecClassKey, kSecAttrApplicationTag: wrapTag, kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecReturnRef: true,
        ]
        if let context { query[kSecUseAuthenticationContext] = context }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess { return (result as! SecKey) }
        guard status == errSecItemNotFound else { throw StellarError.invalidResponse("keychain error \(status)") }
        guard create else { return nil }
        var error: Unmanaged<CFError>?
        var privateAttributes: [CFString: Any] = [kSecAttrIsPermanent: true, kSecAttrApplicationTag: wrapTag]
        var attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]
        #if !targetEnvironment(simulator)
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, [.privateKeyUsage, .userPresence], &error
        ) else { throw error!.takeRetainedValue() as Error }
        privateAttributes[kSecAttrAccessControl] = access
        attributes[kSecAttrTokenID] = kSecAttrTokenIDSecureEnclave
        #endif
        attributes[kSecPrivateKeyAttrs] = privateAttributes
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else { throw error!.takeRetainedValue() as Error }
        return key
    }

    /// Toutes les graines du téléphone, rouvertes avec `context` (le Face ID du déverrouillage) ; celles gardées en clair
    /// sont scellées au passage. Une clé de l'enclave disparue fait oublier ses chiffrés ; un refus les laisse.
    static func openAll(context: LAContext?) -> [String: Data] {
        var seeds: [String: Data] = [:]
        // Clé introuvable (code retiré puis remis) : ses chiffrés sont oubliés **avant** qu'une graine en clair n'en crée
        // une nouvelle, sous laquelle ils ne s'ouvriraient plus et ne seraient jamais reconnus comme perdus.
        if case .some(nil) = try? wrapKey(context: context, create: false) {
            mains().filter { item($0)?.isSealed == true }.forEach(forget)
        }
        for main in mains() {
            guard let item = item(main) else { continue }
            if !item.isSealed {
                seal(item, context: context)
                seeds[main] = item.data
                continue
            }
            do {
                seeds[main] = try open(item.data, context: context)
            } catch is KeyGone {
                forget(main)
            } catch {
                // Annulé ou refusé : le chiffré reste, la prochaine demande le rouvrira.
            }
        }
        return seeds
    }

    static func forget(_ main: String) {
        SecItemDelete(query(main) as CFDictionary)
    }

    /// Effacer le téléphone efface aussi les graines et la clé de l'enclave : la passkey les redonne.
    static func eraseAll() {
        SecItemDelete(query(nil) as CFDictionary)
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: wrapTag] as CFDictionary)
    }
}

/// Les graines ouvertes pour la durée d'une session : un seul Face ID à l'ouverture de l'app, puis aucune demande pour
/// une signature du compte de frais, jusqu'au passage en arrière-plan.
///
/// - `open` : au déverrouillage, avec le Face ID qui vient de réussir, toutes les graines du téléphone sont rouvertes
///   (et celles gardées en clair, scellées). Le contexte n'est pas gardé.
/// - `close` : en arrière-plan, tout est oublié (au mieux : Swift et le SDK Stellar gardent leurs propres copies).
/// - Tant que l'écran de verrouillage est là, une demande **attend** le déverrouillage : jamais de seconde fenêtre,
///   jamais de passkey à la place.
/// - Sans verrou (aucun compte ouvert, pendant une création) : une graine scellée pas encore ouverte l'est par iOS, qui
///   demande Face ID.
@Observable
final class FeeKeyVault {
    static let shared = FeeKeyVault()

    /// L'écran de verrouillage de l'app est là.
    private(set) var isLocked = false
    /// Un déverrouillage a ouvert les graines de ce téléphone depuis le dernier passage en arrière-plan.
    private(set) var isOpen = false
    /// Les graines ouvertes, par Main. Lire ici ne demande ni n'attend rien (le renvoi au Main ne se fait que si elle l'est).
    private(set) var seeds: [String: Data] = [:]
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Compte les fermetures : une ouverture qui finit après un passage en arrière-plan est jetée, jamais gardée derrière
    /// l'écran de verrouillage.
    private var closings = 0

    /// Le verrou se ferme (lancement, arrière-plan) ou s'ouvre sans Face ID (plus de compte ouvert).
    func setLocked(_ locked: Bool) {
        isLocked = locked
        if !locked { resumeWaiting() }
    }

    /// Déverrouillé par Face ID (ou le code) : `context` est celui qui vient de réussir ; `nil` sans code sur l'iPhone.
    /// Hors du fil principal : si iOS devait redemander Face ID, l'écran ne gèlerait pas.
    func open(context: LAContext?) async {
        nonisolated(unsafe) let context = context
        let closing = closings
        let opened = await Task.detached { FeeKeyStore.openAll(context: context) }.value
        guard closing == closings else { return }
        seeds.merge(opened) { $1 }
        isOpen = true
        isLocked = false
        resumeWaiting()
    }

    /// Arrière-plan : tout ce qui a été ouvert est oublié ; `locked` si l'app se verrouille.
    func close(locked: Bool) {
        closings += 1
        seeds = [:]
        isOpen = false
        isLocked = locked
    }

    /// La graine de `main` : `nil` s'il n'y en a pas ici. Attend le déverrouillage si l'app est verrouillée.
    func seed(for main: String) async throws -> Data? {
        while isLocked { await withCheckedContinuation { waiting.append($0) } }
        if let seed = seeds[main] { return seed }
        guard let item = FeeKeyStore.item(main) else { return nil }
        guard item.isSealed else {
            seeds[main] = item.data
            return item.data
        }
        let sealed = item.data, closing = closings
        do {
            // iOS montre Face ID : jamais sur le fil principal.
            let seed = try await Task.detached { try FeeKeyStore.open(sealed, context: nil) }.value
            guard closing == closings else { throw FeeAccountError.locked }
            seeds[main] = seed
            return seed
        } catch is FeeKeyStore.KeyGone {
            FeeKeyStore.forget(main)
            return nil
        } catch {
            throw FeeAccountError.locked
        }
    }

    /// Garde une graine qu'on a en main (naissance, connexion, passkey ajoutée) : elle sert tout de suite, sans Face ID.
    func save(seed: Data, credential: Data, for main: String) throws {
        try FeeKeyStore.save(seed: seed, credential: credential, for: main)
        seeds[main] = seed
    }

    func forget(_ main: String) {
        FeeKeyStore.forget(main)
        seeds[main] = nil
    }

    func eraseAll() {
        FeeKeyStore.eraseAll()
        seeds = [:]
    }

    private func resumeWaiting() {
        let resumed = waiting
        waiting = []
        resumed.forEach { $0.resume() }
    }
}
