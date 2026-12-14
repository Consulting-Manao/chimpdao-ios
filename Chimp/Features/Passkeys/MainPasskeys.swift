import Observation
import SwiftUI

/// Les passkeys du Main, sur sa page : la liste lue sur la chaîne (`passkeys()`, la seule source de vérité), et de quoi
/// en ajouter ou en retirer une. Caché là où le réseau ne publie pas de code de compte à passkeys (le mainnet
/// aujourd'hui). Un Main sur un code plus ancien est invité à se mettre à jour d'abord : c'est le parcours de mise à jour
/// de Main qui le fait, pas un second.
@MainActor
@Observable
final class MainPasskeysModel {
    enum State: Equatable {
        case hidden
        case loading
        /// Le Main ne tourne pas encore sur la tête de la flotte, qui connaît les passkeys.
        case needsUpdate
        case ready([PasskeySigner])
        case failed(String)
    }

    private(set) var state = State.loading
    let account: String
    /// Sans carte, la dernière passkey ne peut pas partir (`LastSigner`).
    let hasCards: Bool
    private let config: ChimpNetworkConfig
    private let updates: UpdatesService
    private let service: PasskeyChangeService

    init(account: String, hasCards: Bool, config: ChimpNetworkConfig, updates: UpdatesService, service: PasskeyChangeService) {
        self.account = account
        self.hasCards = hasCards
        self.config = config
        self.updates = updates
        self.service = service
    }

    func load() async {
        guard PasskeyAvailability.isConfigured(config) else {
            state = .hidden
            return
        }
        do {
            let (fleet, executables) = try await updates.read(addresses: [account])
            guard PasskeyAvailability.canCreate(fleet: fleet), let head = fleet.account.head else {
                state = .hidden
                return
            }
            guard let executable = executables[account], UpdateRun.runs(executable, head) else {
                state = .needsUpdate
                return
            }
            state = .ready(try await service.passkeys(of: account))
        } catch {
            state = .failed(OnboardingModel.details(error))
        }
    }
}

extension MainPasskeysModel {
    static func live(account: String, session: AppSession) -> MainPasskeysModel {
        let hasCards = !(session.wallet.account?.cards.isEmpty ?? true)
        return MainPasskeysModel(
            account: account, hasCards: hasCards, config: session.config,
            updates: UpdatesModel.liveService(session.config),
            service: PasskeyChangeModel.liveService(session)
        )
    }
}

/// La section « Passkeys » de la page de Main.
struct MainPasskeysSection: View {
    let model: MainPasskeysModel
    var onAdd: () -> Void
    var onRemove: (Data) -> Void
    /// La mise à jour de Main, quand elle est prête. Sans elle, un Main qui doit se mettre à jour ne montre rien ici.
    var onUpdate: (() -> Void)?

    var body: some View {
        if isShown {
            VStack(alignment: .leading, spacing: ChimpSpacing.listGap) {
                ChimpDrawerListTitle(title: "Passkeys")
                    .padding(.top, ChimpSpacing.m)
                content
            }
        }
    }

    /// Sans rien à montrer ni à faire, pas même le titre.
    private var isShown: Bool {
        switch model.state {
        case .hidden: false
        case .needsUpdate: onUpdate != nil
        case .ready, .loading, .failed: true
        }
    }

    /// La fin de la clé publique : la même sur la liste et sur la revue du retrait.
    static func tail(_ publicKey: Data) -> String { "…" + String(publicKey.hexString.suffix(6)) }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .hidden:
            EmptyView()
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
        case .needsUpdate:
            if let onUpdate {
                ChimpGroupedList(rows: [ChimpGroupedRow(id: "update", title: "Update Main to add a passkey", action: onUpdate)])
            }
        case .failed(let details):
            VStack(alignment: .leading, spacing: ChimpSpacing.xs) {
                ChimpySays(text: "I couldn't read Main's passkeys. Check your connection.", pose: .crawl)
                ChimpTechnicalDetails(details: details)
            }
        case .ready(let passkeys):
            let removable = model.hasCards || passkeys.count > 1
            let rows = passkeys.enumerated().map { index, passkey in
                ChimpGroupedRow(id: passkey.publicKey.hexString, title: "Passkey \(index + 1)", value: Self.tail(passkey.publicKey)) {
                    if removable { onRemove(passkey.publicKey) }
                }
            }
            let add = passkeys.count < PasskeyWebAuthn.maxPasskeys
                ? [ChimpGroupedRow(id: "add", title: "Add a passkey", action: onAdd)] : []
            ChimpGroupedList(rows: rows + add)
        }
    }
}
