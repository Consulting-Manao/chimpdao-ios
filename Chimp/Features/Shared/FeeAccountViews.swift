import SwiftUI
import UIKit

/// Le compte de frais à activer : son QR code (pour envoyer depuis un autre appareil), sa copie (depuis une autre app de
/// ce téléphone), une phrase. Montré pendant l'attente d'une naissance, d'un ajout de passkey, et sur le Wallet tant qu'il
/// n'a rien reçu.
struct FeeAccountFundingView: View {
    let address: String
    var isWaiting = true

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
            if isWaiting {
                HStack(spacing: ChimpSpacing.sm) {
                    ProgressView()
                    Text("Waiting for your XLM…")
                        .chimpFont(.bodyM)
                        .foregroundStyle(.chimpTextSecondary)
                }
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
/// mise à jour le paie). « Set up » prend une passkey du Main déjà sur cet iPhone, ou en crée une s'il n'y en a aucune ;
/// « Create a passkey on this iPhone » la crée d'office. « Later » laisse le bandeau du Wallet.
struct FeeSetupSheet: View {
    let onSetUp: () -> Void
    let onCreate: () -> Void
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
            Text("Your network fees now come from your own fee account. Set it up and add \(FeeAccount.activationXLM) XLM to keep using ChimpDAO.")
                .chimpFont(.bodyL)
                .lineSpacing(4)
                .multilineTextAlignment(.center)
                .foregroundStyle(.chimpTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, ChimpSpacing.sm)
            VStack(spacing: 11) {
                ChimpButton("Set up", action: onSetUp)
                ChimpButton("Create a passkey on this iPhone", kind: .secondary, action: onCreate)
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

/// Le bandeau du Wallet : le compte de frais à mettre en place, à financer, ou qui baisse. Sa recharge part du Main.
struct FeeAccountBanner: View {
    let status: FeeAccountStatus
    let onSetUp: () -> Void
    let onRefill: (FeeAccountState) -> Void

    var body: some View {
        switch status {
        case .notSetUp(let problem):
            VStack(alignment: .leading, spacing: ChimpSpacing.sm) {
                Text("Set up your fee account")
                    .chimpFont(.sheetTitle)
                    .foregroundStyle(.chimpTextPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text("It pays your network fees. Set it up, then add \(FeeAccount.activationXLM) XLM.")
                    .chimpFont(.bodyM)
                    .foregroundStyle(.chimpTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let problem { ChimpNoticeBanner(text: "\(problem)", marker: .error) }
                ChimpButton(problem == nil ? "Set up" : "Try again", kind: .secondary) { onSetUp() }
            }
        case .unfunded(let address):
            FeeAccountFundingView(address: address, isWaiting: false)
        case .funded(let state) where !state.canPay:
            // La recharge depuis le Main est elle-même une transaction : elle ne passerait pas.
            FeeAccountFundingView(address: state.address, isWaiting: false)
        case .funded(let state) where state.isLow:
            VStack(alignment: .leading, spacing: ChimpSpacing.sm) {
                ChimpNoticeBanner(text: "Fee account low: \(FeeAccount.xlm(state.spendable)) XLM left.", marker: .error)
                ChimpButton("Refill \(FeeAccount.xlm(state.refill)) XLM", kind: .secondary) { onRefill(state) }
            }
        case .funded:
            EmptyView()
        }
    }
}

/// Settings › Network fees › Fee account : le compte de frais du Main ouvert. L'état et les actions sont ceux du Wallet
/// (`MainTabView`). C'est ici, et seulement ici, qu'on gérerait un jour un changement de passkey.
struct FeeAccountSettingsView: View {
    let status: FeeAccountStatus?
    let isBusy: Bool
    let onSetUp: () -> Void
    let onNewPasskey: () -> Void
    let onRefill: (FeeAccountState) -> Void
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "Fee account", subtitle: "Pays your network fees", onBack: onBack)
            ScrollView {
                VStack(alignment: .leading, spacing: ChimpSpacing.l) { content }
                    .padding(.horizontal, ChimpSpacing.xxl)
                    .padding(.vertical, ChimpSpacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color(.chimpBackground))
    }

    @ViewBuilder
    private var content: some View {
        switch status {
        case nil:
            ProgressView().frame(maxWidth: .infinity)
        case .notSetUp(let problem):
            Text("Not set up on this iPhone yet.")
                .chimpFont(.bodyM)
                .foregroundStyle(.chimpTextSecondary)
            if let problem { ChimpNoticeBanner(text: "\(problem)", marker: .error) }
            VStack(spacing: 11) {
                ChimpButton("Set up", isLoading: isBusy, action: onSetUp)
                ChimpButton("Create a passkey on this iPhone", kind: .secondary, action: onNewPasskey)
                    .disabled(isBusy)
            }
        case .unfunded(let address):
            FeeAccountFundingView(address: address)
        case .funded(let state):
            FeeAccountAddressView(address: state.address)
                .frame(maxWidth: .infinity)
            ChimpGroupedBox {
                ChimpSettingsControlRow(title: "Balance") {
                    Text(verbatim: "\(FeeAccount.xlm(state.balance)) XLM")
                        .chimpFont(.captionS)
                        .foregroundStyle(.chimpTextSecondary)
                }
            }
            if !state.canPay {
                // La recharge depuis le Main est elle-même une transaction : elle ne passerait pas.
                ChimpNoticeBanner(text: "Almost empty. Send XLM to it from an exchange or another wallet.", marker: .error)
            } else if state.isLow {
                ChimpButton("Refill \(FeeAccount.xlm(state.refill)) XLM from Main", kind: .secondary) { onRefill(state) }
            }
            Text("Extra above \(FeeAccount.xlm(FeeAccount.keep)) XLM goes back to your Main.")
                .chimpFont(.caption)
                .foregroundStyle(.chimpTextSecondary)
        }
    }
}
