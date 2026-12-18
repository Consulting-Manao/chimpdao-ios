import Foundation
import Observation

/// Les mises à jour du code : chaque contrat du compte et où il en est (`UpdatesList.tsx` du terminal), lus sur la
/// chaîne. Le Main account d'abord, puis le wallet de chaque carte. Chaque page de tiroir montre la sienne. Ne fait aucune crypto : `UpdatesService`.
@Observable
final class UpdatesModel {
    struct Row: Identifiable, Equatable {
        enum Subject: Equatable {
            case account
            case card(key: String, name: String, color: ChimpCardColor, number: String, chip: ChipKind?)
        }

        let subject: Subject
        let address: String
        /// `nil` : pas encore lu, ou contrat absent (archivé, jamais déployé).
        var status: UpdateStatus?
        /// La tête du code livré avec l'app pour ce contrat, une fois la ligne lue.
        var head: String?
        /// Celle que la chaîne nomme : un apply dû figerait le wallet sur elle (`readOwedApply`).
        var chainHead: String?
        /// Le wallet d'une carte, à jour, doit encore son `apply_upgrade_policy` (CLIENT-INTEGRATION §6.7) : « Check again »
        /// le paie, sans carte. `nil` : pas lu (`readOwedApply`), ou lecture ratée.
        var owesApply: Bool?

        var id: String { address }

        var isAccount: Bool { subject == .account }

        /// Le code qui juge ce contrat : `account` pour le Main, `pocket` pour le wallet d'une carte.
        var component: ContractComponent { isAccount ? .account : .pocket }

        /// La mise à jour à faire, seulement pour une ligne « Update ready » : la cible est toujours la tête du code livré.
        var target: UpdateTarget? {
            guard case .available(_, let to) = status else { return nil }
            return UpdateTarget(kind: component, address: address, wasmHash: to)
        }

        var isManaged: Bool { status == .managed }

        /// Passer à l'autre politique (`Managed` ⇄ `Manual`). Proposé seulement à un contrat qui fait tourner la tête ou la
        /// suit : un code plus ancien n'a pas forcément `set_upgrade_policy`, et le choix vient avec la mise à jour.
        var policyTarget: UpdateTarget? {
            switch status {
            case .upToDate(let hash): return UpdateTarget(kind: component, address: address, wasmHash: hash, managed: true)
            case .managed: return head.map { UpdateTarget(kind: component, address: address, wasmHash: $0, managed: false) }
            default: return nil
            }
        }
    }

    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(details: String)
    }

    private(set) var rows: [Row] = []
    private(set) var phase = Phase.idle
    /// La version visée par les mises à jour en attente (tête du code livré) : ce que la pop-up annonce.
    private(set) var pendingHead: String?
    /// « Later » : plus de pop-up jusqu'au prochain lancement de l'app.
    private var dismissedThisLaunch = false
    /// La dernière lecture lancée : seule elle écrit, une plus ancienne (lancée avant que le Wallet connaisse les cartes)
    /// ne remet pas Main seul.
    private var reading = 0

    let session: AppSession
    let service: UpdatesService

    init(session: AppSession, service: UpdatesService) {
        self.session = session
        self.service = service
    }

    /// Lignes qui proposent une mise à jour.
    var readyCount: Int { rows.filter { $0.target != nil }.count }

    /// Le contrat de cette adresse (Main ou le wallet d'une carte) a une mise à jour prête.
    func isReady(_ address: String?) -> Bool {
        rows.contains { $0.address == address && $0.target != nil }
    }

    /// Faut-il montrer la pop-up « An update is ready » ? Une fois par version de ChimpDAO, et une fois par lancement
    /// après un « Later » : jamais un rappel qui revient sans cesse. Jamais pendant une opération en attente.
    var shouldAnnounce: Bool {
        guard let pendingHead, !dismissedThisLaunch, session.wallet.pendingSend == nil else { return false }
        return session.preferences.lastUpdateNotice != ContractUpdates.normHash(pendingHead)
    }

    /// La pop-up a été montrée pour cette version : elle ne reviendra que pour la suivante.
    func announced() {
        guard let pendingHead else { return }
        session.preferences.lastUpdateNotice = ContractUpdates.normHash(pendingHead)
    }

    /// « Later » : rien jusqu'au prochain lancement, et la version reste à proposer (la ligne de la page du tiroir reste).
    func postpone() {
        dismissedThisLaunch = true
    }

    /// Les contrats à juger : le Main account, puis le wallet de chaque carte que le Wallet a lu (noms et couleurs du
    /// téléphone, comme partout).
    static func subjects(account: String?, cards: [CardBalance], saved: [SavedCard]) -> [Row] {
        var rows: [Row] = []
        if let account { rows.append(Row(subject: .account, address: account)) }
        for card in cards {
            guard let pocket = card.pocket else { continue }
            let mine = saved.first { $0.publicKey == card.id }
            rows.append(Row(
                subject: .card(
                    key: card.id, name: mine?.name ?? card.name,
                    color: mine?.chimpColor ?? card.color, number: card.number, chip: card.chip
                ),
                address: pocket
            ))
        }
        return rows
    }

    /// Relit la flotte et le code de chaque contrat, puis juge chacun contre le code livré avec l'app : le compte contre le
    /// code `account`, chaque wallet contre `pocket`. La flotte lue ne fait que retenir une proposition.
    func refresh(cards: [CardBalance]) async {
        let subjects = Self.subjects(account: session.wallet.account?.address, cards: cards, saved: session.wallet.account?.cards ?? [])
        guard !subjects.isEmpty else {
            rows = []
            pendingHead = nil
            phase = .loaded
            return
        }
        if rows.map(\.address) != subjects.map(\.address) { rows = subjects }
        phase = .loading
        reading += 1
        let this = reading
        do {
            let (fleet, executables) = try await service.read(addresses: subjects.map(\.address))
            guard this == reading else { return }
            rows = subjects.map { row in
                var row = row
                let published = session.config.contracts.code(row.component)
                row.status = executables[row.address].map {
                    ContractUpdates.status(published: published, chain: fleet.target(row.component), current: $0)
                }
                row.head = published.head
                row.chainHead = fleet.target(row.component).head.map(ContractUpdates.normHash)
                return row
            }
            pendingHead = rows.compactMap(\.target).first?.wasmHash
            phase = .loaded
        } catch {
            guard this == reading else { return }
            phase = .failed(details: error.technicalDetails)
        }
    }

    /// Le wallet de cette carte doit-il encore son apply ? Une simulation, lue pour sa page Code seulement, après
    /// `refresh`. Seulement un wallet qui fait tourner la tête, tant que la chaîne nomme la même : sur un code plus ancien,
    /// l'apply le figerait sur une tête que sa carte n'a pas acceptée.
    func readOwedApply(_ address: String) async {
        guard let row = rows.first(where: { $0.address == address }), !row.isAccount,
              case .upToDate(let hash) = row.status, row.chainHead == hash else { return }
        let owes = try? await service.owesPolicyApply(address)
        guard let index = rows.firstIndex(where: { $0.address == address }) else { return }
        rows[index].owesApply = owes
    }

    /// « Check again » sur un wallet qui doit encore son apply : `check` le paie, sans carte ; la ligne se relit ensuite.
    func finishApply(_ row: Row) async throws {
        guard row.owesApply == true, case .upToDate(let hash) = row.status else { return }
        _ = try await service.check(UpdateTarget(kind: .pocket, address: row.address, wasmHash: hash))
    }
}
