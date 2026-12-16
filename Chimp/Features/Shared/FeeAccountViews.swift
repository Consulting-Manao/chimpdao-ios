import SwiftUI
import UIKit

/// Le compte de frais à activer : son QR code (pour envoyer depuis un autre appareil), sa copie (depuis une autre app de
/// ce téléphone), une phrase. Montré pendant l'attente d'une naissance et d'un ajout de passkey.
struct FeeAccountFundingView: View {
    let address: String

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
            FeeWaitingRow()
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
            Text("Your network fees now come from your own fee account. Set it up, then send it \(FeeAccount.activationXLM) XLM.")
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

/// « Waiting for your XLM… » : le compte de frais attend un envoi venu d'ailleurs.
private struct FeeWaitingRow: View {
    var body: some View {
        HStack(spacing: ChimpSpacing.sm) {
            ProgressView()
            Text("Waiting for your XLM…")
                .chimpFont(.bodyM)
                .foregroundStyle(.chimpTextSecondary)
        }
    }
}

/// Un montant de compte de frais à l'écran : deux décimales au plus. Vers le bas pour ce qui reste, vers le haut pour ce
/// qu'il faut envoyer.
private func feeXLM(_ stroops: Int64, up: Bool = false) -> String {
    var exact = Decimal(max(0, stroops)) / 10_000_000
    var shown = Decimal()
    NSDecimalRound(&shown, &exact, 2, up ? .up : .down)
    return "\(shown)"
}

/// Le bandeau du Wallet : une ligne et une pilule vers Settings › Fee account, seulement quand le compte de frais demande
/// quelque chose. Aucune pilule ne déplace d'argent depuis le Wallet.
struct FeeAccountBanner: View {
    let status: FeeAccountStatus
    let onOpen: () -> Void

    var body: some View {
        switch status {
        case .notSetUp: banner("Set up your fee account", pill: "Set up")
        case .unfunded: banner("Your fee account needs \(FeeAccount.activationXLM) XLM", pill: "Activate")
        case .funded(let state) where !state.canPay: banner("Your fee account needs XLM", pill: "Add XLM")
        case .funded(let state) where state.isLow: banner("Your fee account is low", pill: "Refill")
        case .funded: EmptyView()
        }
    }

    /// Tout le bandeau ouvre la page ; la pilule reste le bouton pour VoiceOver.
    private func banner(_ text: LocalizedStringKey, pill: LocalizedStringKey) -> some View {
        ChimpNoticeBanner(text: text) { ChimpPillButton(pill, action: onOpen) }
            .contentShape(Rectangle())
            .onTapGesture(perform: onOpen)
    }
}

/// Settings › Network fees › Fee account : le compte de frais du Main ouvert. Le QR seulement quand des XLM doivent venir
/// d'ailleurs ; sinon l'adresse est derrière sa ligne. L'état et les actions sont ceux du Wallet (`MainTabView`). Un
/// changement de passkey, s'il en faut un jour, se fera ici et nulle part ailleurs.
struct FeeAccountSettingsView: View {
    let status: FeeAccountStatus?
    let isBusy: Bool
    let onSetUp: () -> Void
    let onNewPasskey: () -> Void
    let onRefill: (FeeAccountState) -> Void
    /// Relu tant que la page est ouverte : les XLM arrivent d'un autre wallet, sans rien toucher ici.
    let onRefresh: () async -> Void
    let onBack: () -> Void

    @Environment(\.chimpScreenInsets) private var screenInsets
    @State private var isShowingAddress = false

    var body: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "Fee account", subtitle: "Pays your network fees", onBack: onBack)
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 0) { content }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, ChimpSpacing.xxl)
                        .padding(.top, ChimpSpacing.xl)
                        .padding(.bottom, screenInsets.hasHomeIndicator ? ChimpSpacing.bottomBar.bottom : ChimpSpacing.xl)
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .background(Color(.chimpBackground))
        .task { while (try? await Task.sleep(for: .seconds(10))) != nil { await onRefresh() } }
        .sensoryFeedback(.success, trigger: isReady) { _, ready in ready }
        .chimpSheet(isPresented: $isShowingAddress, fitsContent: true) { addressSheet }
    }

    private var isReady: Bool { if case .funded(let state) = status, state.canPay { true } else { false } }

    @ViewBuilder
    private var content: some View {
        switch status {
        case nil:
            hero(spendable: 0)
                .redacted(reason: .placeholder)
        case .notSetUp(let problem):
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
            if problem == nil {
                Text("Set it up, then send it \(FeeAccount.activationXLM) XLM.")
                    .chimpFont(.bodyM)
                    .foregroundStyle(.chimpTextSecondary)
                    .padding(.top, ChimpSpacing.sm)
            }
            if let problem {
                ChimpySays(text: "\(problem)", pose: .head)
                    .multilineTextAlignment(.leading)
                    .padding(.top, ChimpSpacing.l)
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
        case .unfunded(let address):
            Text("Send \(FeeAccount.activationXLM) XLM to activate it")
                .chimpFont(.sheetTitle)
                .foregroundStyle(.chimpTextPrimary)
                .accessibilityAddTraits(.isHeader)
            Text("From an exchange or another wallet, not from Main.")
                .chimpFont(.bodyM)
                .foregroundStyle(.chimpTextSecondary)
                .padding(.top, ChimpSpacing.sm)
            FeeAccountAddressView(address: address)
                .padding(.top, ChimpSpacing.xxxl)
            FeeWaitingRow()
                .padding(.top, ChimpSpacing.l)
        case .funded(let state) where !state.canPay:
            // La recharge depuis le Main est elle-même une transaction : elle ne passerait pas.
            hero(spendable: state.spendable, isShort: true) {
                Text("Not enough to pay a fee. Send \(FeeAccount.activationXLM) XLM from an exchange or another wallet.")
                    .chimpFont(.bodyM)
                    .foregroundStyle(.chimpTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, ChimpSpacing.xs)
            }
            FeeAccountAddressView(address: state.address)
                .padding(.top, ChimpSpacing.xxxl)
            FeeWaitingRow()
                .padding(.top, ChimpSpacing.l)
        case .funded(let state):
            hero(spendable: state.spendable) {
                if state.isLow {
                    Text("Running low")
                        .chimpFont(.captionStrong)
                        .foregroundStyle(.chimpTextPrimary)
                }
                Text("Plus 1 XLM locked by the network.")
                    .chimpFont(.captionS)
                    .foregroundStyle(.chimpTextSecondary)
            }
            ChimpGroupedBox {
                ChimpSettingsRow(title: "Address", value: DrawerDetailView.shortAddress(state.address)) { isShowingAddress = true }
            }
            .padding(.top, ChimpSpacing.sectionGap)
            if state.isLow {
                Spacer(minLength: ChimpSpacing.xl)
                ChimpButton("Refill \(feeXLM(state.refill, up: true)) XLM from Main") { onRefill(state) }
            }
        }
    }

    /// Ce qui reste pour les frais, en texte seul (rien qui ressemble à un bouton) : l'état se lit à la phrase dessous et
    /// à ce que la page propose (rien, la recharge, ou le QR). `isShort` : le montant en rouge, comme un montant trop petit
    /// dans Swap.
    private func hero(spendable: Int64, isShort: Bool = false, @ViewBuilder caption: () -> some View = { EmptyView() }) -> some View {
        VStack(spacing: ChimpSpacing.xs) {
            Text("Left for fees")
                .chimpFont(.label)
                .textCase(.uppercase)
                .foregroundStyle(.chimpTextSecondary)
            Text(verbatim: "\(feeXLM(spendable)) XLM")
                .chimpFont(.amountL)
                .foregroundStyle(isShort ? Color(.chimpNegative) : Color(.chimpTextPrimary))
            caption()
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var addressSheet: some View {
        if case .funded(let state) = status {
            VStack(spacing: ChimpSpacing.l) {
                Text("Fee account address")
                    .chimpFont(.sheetTitle)
                    .foregroundStyle(.chimpTextPrimary)
                    .accessibilityAddTraits(.isHeader)
                FeeAccountAddressView(address: state.address)
                Text("Above \(FeeAccount.xlm(FeeAccount.keep)) XLM, the extra goes back to Main.")
                    .chimpFont(.captionS)
                    .foregroundStyle(.chimpTextSecondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, ChimpSpacing.xxl)
        }
    }
}
