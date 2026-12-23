import SwiftUI
import UIKit

/// Le compte de frais à activer : son QR code (pour envoyer depuis un autre appareil), sa copie (depuis une autre app de
/// ce téléphone), une phrase. Montré pendant l'attente d'une naissance et d'un ajout de passkey.
struct FeeAccountFundingView: View {
    let address: String
    /// Ce que l'attente a lu de ce compte (`waitForFunds`) ; rien tant qu'il n'existe pas sur le réseau.
    private var state: FeeAccountState? { FeeFundingProgress.shared.states[address] }

    var body: some View {
        VStack(spacing: ChimpSpacing.m) {
            Text("Send \(FeeAccount.activationXLM) XLM to activate your fee account")
                .chimpFont(.sheetTitle)
                .foregroundStyle(.chimpTextPrimary)
                .accessibilityAddTraits(.isHeader)
            // Revue E : l'argent déjà dans ChimpDAO ne peut pas l'ouvrir (un envoi depuis le Main paie lui-même des
            // frais, et un transfert vers un compte qui n'existe pas encore ne le crée pas).
            Text("It pays your network fees. Send from an exchange or another wallet, not from ChimpDAO.")
                .chimpFont(.bodyM)
                .foregroundStyle(.chimpTextSecondary)
            FeeAccountAddressView(address: address)
                .padding(.top, ChimpSpacing.sm)
            HStack(spacing: ChimpSpacing.sm) {
                ProgressView()
                Text(state.map { "Received \(feeXLM($0.balance)) of \(FeeAccount.activationXLM) XLM" } ?? "Waiting for your XLM…")
                    .chimpFont(.bodyM)
                    .foregroundStyle(.chimpTextSecondary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
    }
}

/// L'adresse d'un compte de frais : le QR code de l'adresse G seule (comme Recevoir), et la pilule qui la copie.
struct FeeAccountAddressView: View {
    let address: String
    @State private var copied = false

    var body: some View {
        VStack(spacing: ChimpSpacing.l) {
            ChimpQRCode(message: address)
                .accessibilityLabel(Text("QR code of your fee account"))
            ChimpAddressPill(address: DrawerDetailView.shortAddress(address), isCopied: copied) {
                UIPasteboard.general.string = address
                copied = true
            }
        }
        .sensoryFeedback(.success, trigger: copied)
    }
}

/// Le compte de frais à mettre en place, annoncé comme une mise à jour : rien ne part sans lui (chaque envoi, carte et
/// mise à jour le paie). « Set up » prend une passkey du Main déjà sur cet iPhone, ou en crée une s'il n'y en a aucune.
/// « Later » laisse le bandeau du Wallet. La forme de `UpdateNoticeSheet`.
struct FeeSetupSheet: View {
    let onSetUp: () -> Void
    let onLater: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(.chimpyTeacher)
                .resizable()
                .scaledToFit()
                .frame(height: 150)
                .chimpBob(duration: 3.4)
                .accessibilityHidden(true)
            Text("Set up your fee account")
                .chimpFont(.sheetTitle)
                .multilineTextAlignment(.center)
                .foregroundStyle(.chimpTextPrimary)
                .padding(.top, ChimpSpacing.m)
                .accessibilityAddTraits(.isHeader)
            Text("Your network fees now come from your own fee account. Set it up, then, if it's new, send it \(FeeAccount.activationXLM) XLM.")
                .chimpFont(.bodyL)
                .lineSpacing(4)
                .multilineTextAlignment(.center)
                .foregroundStyle(.chimpTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, ChimpSpacing.sm)
            VStack(spacing: 11) {
                ChimpButton("Set up", action: onSetUp)
                ChimpButton("Later", kind: .link, action: onLater)
            }
            .padding(.top, ChimpSpacing.xl)
        }
        .padding(.horizontal, ChimpSpacing.xxl)
    }
}

/// Le compte de frais du Main ouvert, tel que ce téléphone le connaît (sans rien demander à la passkey).
enum FeeAccountStatus: Equatable {
    /// Ce téléphone n'en connaît pas (un Main d'avant les comptes de frais, ou ouvert ici sans sa passkey), ou la passkey
    /// qui le déverrouille n'est pas encore sur le Main. `problem` : pourquoi la dernière mise en place a échoué.
    case notSetUp(problem: String?)
    case unfunded(String)
    case funded(FeeAccountState)
}

/// Un montant de compte de frais à l'écran : deux décimales au plus. Vers le bas pour ce qui reste, vers le haut pour ce
/// qu'il faut envoyer.
private func feeXLM(_ stroops: Int64, up: Bool = false) -> String {
    var exact = Decimal(max(0, stroops)) / 10_000_000
    var shown = Decimal()
    NSDecimalRound(&shown, &exact, 2, up ? .up : .down)
    return "\(shown)"
}

/// Le bandeau du Wallet : une ligne et une pilule, seulement quand le compte de frais demande quelque chose. « Set up » et
/// « Refill » ouvrent Settings › Fee account ; « Activate » et « Add XLM » ouvrent Recevoir sur le compte de frais. Aucune
/// pilule ne déplace d'argent depuis le Wallet.
struct FeeAccountBanner: View {
    let status: FeeAccountStatus
    let onOpen: () -> Void
    let onReceive: () -> Void

    var body: some View {
        switch status {
        case .notSetUp: banner("Set up your fee account", pill: "Set up", action: onOpen)
        case .unfunded: banner("Your fee account needs \(FeeAccount.activationXLM) XLM", pill: "Activate", action: onReceive)
        case .funded(let state) where !state.canPay: banner("Your fee account needs XLM", pill: "Add XLM", action: onReceive)
        case .funded(let state) where state.isLow: banner("Your fee account is low", pill: "Refill", action: onOpen)
        case .funded: EmptyView()
        }
    }

    /// Tout le bandeau répond ; la pilule reste le bouton pour VoiceOver.
    private func banner(_ text: LocalizedStringKey, pill: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        ChimpNoticeBanner(text: text) { ChimpPillButton(pill, action: action) }
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
    }
}

/// Settings › More › Fee account, une page de Settings comme les autres : son état en lignes, puis où trouver des
/// XLM (la recharge depuis le Main, une Send ordinaire ; Recevoir sur le compte de frais, avec son QR). Sans compte sur
/// cet iPhone : sa mise en place. L'état et les actions sont ceux du Wallet (`MainTabView`). Un changement de passkey,
/// s'il en faut un jour, se fera ici et nulle part ailleurs.
struct FeeAccountSettingsView: View {
    let status: FeeAccountStatus?
    let isBusy: Bool
    let onSetUp: () -> Void
    let onNewPasskey: () -> Void
    let onRefill: (FeeAccountState) -> Void
    let onReceive: () -> Void
    let onClose: () -> Void
    /// Relu tant que la page est ouverte : les XLM arrivent d'un autre wallet, sans rien toucher ici.
    let onRefresh: () async -> Void
    let onBack: () -> Void

    @Environment(\.chimpScreenInsets) private var screenInsets

    var body: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "Fee account", subtitle: "Pays your network fees", onBack: onBack)
            if case .notSetUp(let problem) = status {
                setUp(problem)
            } else {
                ScrollView {
                    details
                        .padding(.horizontal, ChimpSpacing.xxl)
                        .padding(.vertical, ChimpSpacing.xl)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .background(Color(.chimpBackground))
        .task { while (try? await Task.sleep(for: .seconds(10))) != nil { await onRefresh() } }
        .sensoryFeedback(.success, trigger: isReady) { _, ready in ready }
    }

    private var funded: FeeAccountState? { if case .funded(let state) = status { state } else { nil } }
    private var isReady: Bool { funded?.canPay == true }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            ChimpSectionLabel("Balance")
            ChimpGroupedBox {
                valueRow("Left for fees", "\(feeXLM(funded?.spendable ?? 0)) XLM")
                if let state = funded { valueRow("Locked by the network", "\(feeXLM(state.balance - state.spendable)) XLM") }
            }
            .padding(.top, ChimpSpacing.s)
            if let need {
                caption(need)
            }

            ChimpSectionLabel("Add XLM")
                .padding(.top, ChimpSpacing.sectionGap)
            ChimpGroupedBox {
                // La recharge depuis le Main est elle-même une transaction : seulement quand ce compte peut la payer.
                if let state = funded, state.canPay, state.isLow {
                    ChimpSettingsRow(title: "Refill from Main", value: "\(feeXLM(state.refill, up: true)) XLM") { onRefill(state) }
                }
                ChimpSettingsRow(title: "Receive XLM", value: String(localized: "From another wallet"), action: onReceive)
            }
            .padding(.top, ChimpSpacing.s)
            if let state = funded, state.canPay, !FeeTopUp.isExpected(on: state.address) {
                caption("Above \(FeeAccount.xlm(FeeAccount.keep)) XLM, the extra goes back to Main.")
            }
            // Comme « Erase everything on this phone » : rare et sans retour, en bas, en rouge. Seulement quand le compte
            // paie sa propre fermeture.
            if funded?.canMerge == true {
                Button(action: onClose) {
                    Text("Close fee account")
                        .chimpFont(.link)
                        .foregroundStyle(.chimpNegative)
                        .frame(maxWidth: .infinity, minHeight: ChimpSize.minimumTouchTarget)
                }
                .buttonStyle(ChimpPressableStyle())
                .padding(.top, ChimpSpacing.sectionGap)
            }
        }
        .redacted(reason: status == nil ? .placeholder : [])
    }

    /// Une phrase sous le solde, seulement quand il manque quelque chose ; le mot d'état est celui de la liste de Settings.
    private var need: LocalizedStringKey? {
        switch status {
        case .funded(let state) where !state.canPay: "Not enough to pay a fee, so Main can't refill it. Send XLM from another wallet."
        case .funded(let state) where state.isLow: "Running low. Refill it from Main."
        case .unfunded: "Send \(FeeAccount.activationXLM) XLM from an exchange or another wallet to activate it."
        case .funded, .notSetUp, nil: nil
        }
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .chimpFont(.captionS)
            .foregroundStyle(.chimpTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, ChimpSpacing.s)
    }

    private func valueRow(_ title: LocalizedStringKey, _ value: String) -> some View {
        ChimpSettingsControlRow(title: title) {
            Text(verbatim: value)
                .chimpFont(.captionS)
                .foregroundStyle(.chimpTextSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// Aucun compte de frais sur cet iPhone : Chimpy, une phrase, « Set up » en bas, comme une annonce.
    private func setUp(_ problem: String?) -> some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    // Chimpy une fois par moment : après un échec, c'est lui qui le dit.
                    if problem == nil {
                        Image(.chimpyTeacher)
                            .resizable()
                            .scaledToFit()
                            .frame(height: 150)
                            .padding(.bottom, ChimpSpacing.m)
                            .accessibilityHidden(true)
                    }
                    Text("Not set up on this iPhone")
                        .chimpFont(.sheetTitle)
                        .foregroundStyle(.chimpTextPrimary)
                        .accessibilityAddTraits(.isHeader)
                    if let problem {
                        ChimpySays(text: "\(problem)", pose: .head)
                            .multilineTextAlignment(.leading)
                            .padding(.top, ChimpSpacing.l)
                    } else {
                        Text("Set it up, then, if it's new, send it \(FeeAccount.activationXLM) XLM.")
                            .chimpFont(.bodyM)
                            .foregroundStyle(.chimpTextSecondary)
                            .padding(.top, ChimpSpacing.sm)
                    }
                    Spacer(minLength: ChimpSpacing.xl)
                    VStack(spacing: 11) {
                        ChimpButton("Set up", isLoading: isBusy, action: onSetUp)
                        if problem != nil {
                            // Après un échec seulement : la seule fois où « une autre passkey » répond à une question.
                            ChimpButton("Create a new passkey instead", kind: .link, action: onNewPasskey)
                                .disabled(isBusy)
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.top, ChimpSpacing.xl)
                .padding(.bottom, screenInsets.hasHomeIndicator ? ChimpSpacing.bottomBar.bottom : ChimpSpacing.xl)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Tout le compte de frais vers un portefeuille de la personne : la mise en garde, l'adresse, « c'est mon portefeuille »,
/// puis l'envoi. Le même formulaire pour une passkey qui n'ouvre aucun compte et pour Settings › Close fee account.
struct FeeAccountSendAllForm: View {
    @Binding var destination: String
    @Binding var isOwnWallet: Bool
    let isWorking: Bool
    let onSend: () -> Void

    var body: some View {
        ChimpNoticeBanner(
            text: "Not to an exchange: exchanges often don't credit this kind of transfer, and the XLM would be lost. Use a wallet whose recovery phrase or passkey you hold.",
            marker: .error
        )
        ChimpInputField {
            TextField("Your wallet's address (G…)", text: $destination)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .chimpFont(.address)
        }
        Toggle(isOn: $isOwnWallet) {
            Text("This is my own wallet, not an exchange")
                .chimpFont(.rowTitle)
                .foregroundStyle(.chimpTextPrimary)
        }
        .toggleStyle(ChimpToggleStyle())
        ChimpButton("Send all my XLM there", isLoading: isWorking, action: onSend)
            .disabled(isWorking || destination.isEmpty || !isOwnWallet)
    }
}

/// Settings › Fee account › Close fee account : tout ce qu'il tient part vers un portefeuille de la personne, et ce
/// téléphone l'oublie. Ensuite, comme pour quelqu'un qui n'en a jamais eu, le Wallet propose « Set up ».
struct FeeAccountCloseView: View {
    let balance: Int64
    let onClose: (String) async throws -> Void
    let onBack: () -> Void

    @State private var destination = ""
    @State private var isOwnWallet = false
    @State private var isWorking = false
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "Close fee account", onBack: onBack)
            ScrollView {
                VStack(alignment: .leading, spacing: ChimpSpacing.m) {
                    Text("All \(feeXLM(balance)) XLM go to a Stellar wallet of yours. Until you set up a new fee account, this iPhone can't pay network fees.")
                        .chimpFont(.bodyM)
                        .foregroundStyle(.chimpTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    FeeAccountSendAllForm(destination: $destination, isOwnWallet: $isOwnWallet, isWorking: isWorking) {
                        Task {
                            isWorking = true
                            defer { isWorking = false }
                            do {
                                try await onClose(destination)
                            } catch {
                                problem = error.localizedDescription
                            }
                        }
                    }
                    if let problem {
                        Text(verbatim: problem)
                            .chimpFont(.captionS)
                            .foregroundStyle(.chimpNegative)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.vertical, ChimpSpacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color(.chimpBackground))
    }
}
