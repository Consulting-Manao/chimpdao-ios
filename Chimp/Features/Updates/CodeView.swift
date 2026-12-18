import SwiftUI

/// Le code d'un tiroir, Main ou le wallet d'une carte (demande du 2026-12-14) : la version qu'il fait tourner, le contrat
/// sur l'explorateur, la mise à jour quand elle est prête, et la politique de mise à jour (CLIENT-INTEGRATION §6.8). La
/// politique est un interrupteur qui se signe comme une mise à jour, puis s'applique sans signature. `Manual` tant que le
/// détenteur n'a pas choisi `Managed`, après avoir lu ce qu'il cède (`explainer`), les deux options à poids égal, aucune
/// recommandée.
struct CodeView: View {
    let address: String
    let updates: UpdatesModel
    /// Relit chaque contrat (après un changement fait).
    let refresh: () async -> Void
    let onUpdate: () -> Void
    let onBack: () -> Void

    @State private var flow: UpdateFlowModel?
    @State private var isAskingConsent = false
    @State private var isApplying = false
    /// Le dernier « Check again » de l'apply dû n'a pas abouti (texte technique).
    @State private var applyFailure: String?
    @Environment(\.openURL) private var openURL

    private var row: UpdatesModel.Row? { updates.rows.first { $0.address == address } }

    /// Relit chaque contrat, puis ce que ce wallet doit encore (son apply).
    private func reload() async {
        await refresh()
        await updates.readOwedApply(address)
    }

    var body: some View {
        Group {
            if let flow { page.updateSigningSheets(flow) } else { page }
        }
        .blocksSwipeBack(flow?.blocksLeaving == true)
        .toolbar(.hidden, for: .navigationBar)
        .task { await reload() }
        .onChange(of: flow?.screen) { _, screen in
            guard case .done = screen else { return }
            Task {
                await reload()
                flow = nil
            }
        }
        .alert(Self.consentTitle(row), isPresented: $isAskingConsent) {
            Button("Choose Managed") { if let target = row?.policyTarget { start(target) } }
            Button("Not now", role: .cancel) {}
        } message: {
            Text(Self.consentBody(row))
        }
    }

    private var page: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "Code", onBack: flow?.blocksLeaving == true ? nil : onBack)
            ScrollView {
                VStack(alignment: .leading, spacing: ChimpSpacing.s) {
                    ChimpGroupedBox {
                        ChimpSettingsControlRow(title: "Version") {
                            Text(verbatim: Self.version(row?.status))
                                .chimpFont(.rowTitle)
                                .foregroundStyle(.chimpTextSecondary)
                        }
                        if row?.target != nil {
                            ChimpSettingsRow(title: "Update to the latest code", action: onUpdate)
                        }
                        ChimpSettingsRow(title: "View on Stellar Expert") {
                            openURL(updates.session.config.explorerURL(contract: address))
                        }
                    }
                    if let row, row.owesApply == true { owedApply(row) }
                    if let row, row.status != nil { policy(row) } else { reading }
                }
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.top, ChimpSpacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color(.chimpBackground))
    }

    @ViewBuilder
    private func policy(_ row: UpdatesModel.Row) -> some View {
        if let target = row.policyTarget {
            ChimpGroupedBox {
                Toggle(isOn: Binding(
                    // Pendant l'envoi, le choix demandé ; sinon, ce que la chaîne a relu.
                    get: { flow?.screen == .updating ? flow?.target.managed == true : row.isManaged },
                    set: { _ in if target.managed == true { isAskingConsent = true } else { start(target) } }
                )) {
                    Text("Automatic updates")
                        .chimpFont(.rowTitle)
                        .foregroundStyle(.chimpTextPrimary)
                }
                .toggleStyle(ChimpToggleStyle())
                .disabled(flow?.isBusy == true || flow?.screen == .updating)
                .padding(.vertical, 11)
                .padding(.horizontal, 15)
                .frame(minHeight: ChimpSize.minimumTouchTarget)
            }
            .padding(.top, ChimpSpacing.l)
            note(Self.explainer(row))
            status
        } else {
            note(Self.unavailable(row))
                .padding(.top, ChimpSpacing.l)
        }
    }

    /// Le wallet fait tourner la version, mais son `apply_upgrade_policy` n'est pas passé (§6.7) : la ligne le propose
    /// jusqu'à ce qu'il passe, à chaque ouverture, sans carte.
    private func owedApply(_ row: UpdatesModel.Row) -> some View {
        VStack(alignment: .leading, spacing: ChimpSpacing.xs) {
            ChimpFieldMessage(text: LocalizedStringKey(UpdateError.applyOwed(transactionHash: nil).localizedDescription), kind: .error)
            if let applyFailure { ChimpTechnicalDetails(details: applyFailure) }
            ChimpButton("Check again", kind: .link, isLoading: isApplying) {
                Task {
                    isApplying = true
                    do {
                        try await updates.finishApply(row)
                        applyFailure = nil
                    } catch {
                        applyFailure = error.technicalDetails
                    }
                    await reload()
                    isApplying = false
                }
            }
        }
        .padding(.top, ChimpSpacing.l)
    }

    /// Le code de ce contrat pas encore lu : la lecture en cours, ou ce qui l'a empêchée. Lu sans rien à juger (contrat
    /// absent) : la version seule (« — »).
    @ViewBuilder
    private var reading: some View {
        switch updates.phase {
        case .idle, .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, ChimpSpacing.l)
        case .failed(let details):
            VStack(alignment: .leading, spacing: ChimpSpacing.xs) {
                ChimpFieldMessage(text: "Couldn't read this code.", kind: .error)
                ChimpTechnicalDetails(details: details)
                ChimpButton("Try again", kind: .link) { Task { await reload() } }
            }
            .padding(.top, ChimpSpacing.l)
        case .loaded:
            EmptyView()
        }
    }

    /// Envoi en cours, ce qui n'a pas abouti (« Check again »), ou le problème d'avant le tap.
    @ViewBuilder
    private var status: some View {
        if let flow {
            if case .failed(let message, let details) = flow.phase {
                VStack(alignment: .leading, spacing: ChimpSpacing.xs) {
                    ChimpFieldMessage(text: LocalizedStringKey(message), kind: .error)
                    ChimpTechnicalDetails(details: details)
                    ChimpButton("Check again", kind: .link) { Task { await flow.checkAgain() } }
                }
            } else if flow.screen == .updating {
                ProgressView().frame(maxWidth: .infinity)
            } else if let problem = flow.problem, !flow.isShowingTapSheet {
                VStack(alignment: .leading, spacing: ChimpSpacing.xxs) {
                    ChimpFieldMessage(text: UpdateFlowView.message(for: problem.kind, row: flow.row), kind: .error)
                    ChimpTechnicalDetails(details: problem.technicalDetails)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .chimpFont(.bodyM)
            .foregroundStyle(.chimpTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func start(_ target: UpdateTarget) {
        guard let row else { return }
        let model = UpdateFlowModel.live(row: row, target: target, session: updates.session, service: updates.service)
        flow = model
        Task { await model.start() }
    }

    // MARK: Textes

    /// « 8c3e10a2 · Latest », « Follows ChimpDAO », « 8c3e10a2 · Update the app ».
    static func version(_ status: UpdateStatus?) -> String {
        switch status {
        case .upToDate(let hash): String(localized: "\(UpdateReviewView.short(hash)) · Latest")
        case .available(let from, _): String(localized: "\(UpdateReviewView.short(from)) · Update ready")
        case .managed: String(localized: "Follows ChimpDAO")
        case .appOutdated(let hash): String(localized: "\(UpdateReviewView.short(hash)) · Update the app")
        case .custom(let hash): hash.map(UpdateReviewView.short) ?? String(localized: "Custom")
        case nil: "—"
        }
    }

    /// La valeur de la ligne « Code » sur la page du tiroir.
    static func summary(_ row: UpdatesModel.Row?) -> String? {
        if row?.target != nil { return String(localized: "Update ready") }
        return row?.isManaged == true ? String(localized: "Automatic") : nil
    }

    // « wallet » pour celui d'une carte.
    private static func explainer(_ row: UpdatesModel.Row) -> String {
        switch (row.isManaged, row.isAccount) {
        case (true, true):
            String(localized: "Managed: ChimpDAO can change this account's code, and new releases arrive without your signature. If a release turns out to be bad, ChimpDAO can move your account back to a good one.")
        case (true, false):
            String(localized: "Managed: ChimpDAO can change this wallet's code, and new releases arrive without your signature. If a release turns out to be bad, ChimpDAO can move your wallet back to a good one.")
        case (false, true):
            String(localized: "Manual: your account keeps the code it runs until you sign to update it. If you accept a release that turns out to be bad, nothing can repair your account.")
        case (false, false):
            String(localized: "Manual: your wallet keeps the code it runs until you sign to update it. If you accept a release that turns out to be bad, nothing can repair your wallet.")
        }
    }

    private static func unavailable(_ row: UpdatesModel.Row) -> String {
        row.isAccount
            ? String(localized: "Updates to this account need your signature. The choice of automatic updates comes with the next update.")
            : String(localized: "Updates to this wallet need your signature. The choice of automatic updates comes with the next update.")
    }

    private static func consentTitle(_ row: UpdatesModel.Row?) -> String {
        row?.isAccount == false
            ? String(localized: "Let ChimpDAO update this wallet?")
            : String(localized: "Let ChimpDAO update this account?")
    }

    private static func consentBody(_ row: UpdatesModel.Row?) -> String {
        row?.isAccount == false
            ? String(localized: "ChimpDAO will be able to change this wallet's code, and new releases will arrive without your signature. If a release turns out to be bad, ChimpDAO can move your wallet back to a good one. You can choose Manual again at any time.")
            : String(localized: "ChimpDAO will be able to change this account's code, and new releases will arrive without your signature. If a release turns out to be bad, ChimpDAO can move your account back to a good one. You can choose Manual again at any time.")
    }
}
