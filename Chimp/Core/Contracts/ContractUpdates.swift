import Foundation

/// Mises à jour du code des contrats (« Updates »), partie **sans réseau** : portage fidèle de
/// `updates.ts` du terminal (et du type `Executable` de `read.ts`). Voir aussi
/// `chimpdao-contracts/docs/CLIENT-INTEGRATION.md` §6.
///
/// Deux faits décident : le code qu'un contrat fait tourner maintenant, et le code publié que l'app livre
/// (`PublishedCode`). La « flotte » lue sur le factory ne fait que retenir une proposition quand elle nomme une
/// autre tête. Le wallet d'une carte (Pocket) est jugé contre le code `pocket`, le Main account contre le code
/// `account`. Qu'on demande d'abord à son détenteur (`Manual`) ou non (`Managed`) ne se décide pas ici : une Pocket
/// qui suit la flotte se lit simplement `managed`.
enum ContractComponent: Equatable, Sendable {
    case pocket
    case account
}

/// Une cible de la flotte telle que `fleet()` la rend : `history` du plus ancien au plus récent, la tête **en
/// dernier**. Une réponse du RPC : elle ne décide jamais d'un hash à signer.
struct FleetTarget: Equatable, Sendable {
    var head: String?
    var history: [String]
}

/// Le code publié d'une sorte de contrat, **livré avec l'app** (`PublishedCode.swift`) : la tête, et tout ce qu'elle a
/// remplacé, du plus ancien au plus récent. C'est lui qui reconnaît un contrat en retard (`available`) et un hash
/// jamais publié (`custom`). La tête est recopiée à part (`*_wasm_hash_*`) : rien ne suppose qu'elle soit la
/// dernière de l'historique.
struct PublishedCode: Equatable, Sendable {
    let head: String
    let history: [String]
}

/// La flotte telle que l'app la juge.
struct Fleet: Equatable, Sendable {
    /// Compteur du factory : il avance à chaque changement de tête.
    var epoch: UInt32
    var pocket: FleetTarget
    var account: FleetTarget

    func target(_ component: ContractComponent) -> FleetTarget {
        switch component {
        case .pocket: pocket
        case .account: account
        }
    }
}

/// D'où vient le code d'un contrat en ce moment (`Executable` de `read.ts`).
enum ContractExecutable: Equatable, Sendable {
    /// Une référence à l'entrée d'un autre contrat (Protocol 28, `ExternalRef`) : une Pocket qui suit la flotte.
    case fleet(owner: String, tag: String)
    /// Un hash à lui : une Pocket figée par sa puce, un Main account, ou tout contrat ordinaire.
    case wasm(hash: String)
    /// Un Stellar Asset Contract, sans wasm.
    case asset
}

/// L'état d'un contrat face au code publié.
enum UpdateStatus: Equatable, Sendable {
    /// Fait tourner la tête.
    case upToDate(hash: String)
    /// Fait tourner une version publiée plus ancienne ; `to` est la tête livrée avec l'app.
    case available(from: String, to: String)
    /// Suit la flotte : la prochaine publication le fait avancer tout seul.
    case managed
    /// La chaîne a changé de tête depuis cette version de l'app, ou le contrat fait tourner une version publiée après
    /// elle : rien n'est proposé avant une mise à jour de l'app.
    case appOutdated(hash: String)
    /// Code jamais publié (ou pas de wasm du tout). Jamais proposé.
    case custom(hash: String?)
}

enum ContractUpdates {
    /// Les hash se comparent en hexadécimal minuscule, sans « 0x » (`normHash`).
    static func normHash(_ hash: String) -> String {
        let lower = hash.lowercased()
        return lower.hasPrefix("0x") ? String(lower.dropFirst(2)) : lower
    }

    /// Juge le code actuel d'un contrat (`updateStatus`) contre le code **livré avec l'app** pour son composant, jamais
    /// contre la tête que la chaîne nomme (revue de sécurité F-98949d6da3) : la clé d'admin du factory la choisit et, volée,
    /// elle ferait signer son propre code. La cible d'une mise à jour est toujours la tête livrée. La flotte lue (`chain`)
    /// ne fait que retenir : si elle nomme une autre tête (une publication plus récente que l'app, un retour en arrière,
    /// une clé volée), rien n'est proposé. Dans l'ordre :
    /// 1. une référence à la flotte la suit : `managed` ;
    /// 2. fait tourner la tête livrée : `upToDate` ;
    /// 3. une version livrée plus ancienne : `available` vers la tête livrée si la chaîne nomme la même, sinon
    ///    `appOutdated` ;
    /// 4. une version que seule la chaîne publie : `appOutdated` ; jamais publiée : `custom`, jamais proposée.
    static func status(published: PublishedCode, chain: FleetTarget, current: ContractExecutable) -> UpdateStatus {
        let hash: String
        switch current {
        case .fleet: return .managed
        case .asset: return .custom(hash: nil)
        case .wasm(let wasm): hash = normHash(wasm)
        }
        let head = normHash(published.head)
        if hash == head { return .upToDate(hash: hash) }
        let chainHead = chain.head.map(normHash)
        if published.history.contains(where: { normHash($0) == hash }) {
            return chainHead == head ? .available(from: hash, to: head) : .appOutdated(hash: hash)
        }
        return chainHead == hash || chain.history.contains { normHash($0) == hash } ? .appOutdated(hash: hash) : .custom(hash: hash)
    }
}
