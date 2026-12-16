import SwiftUI
import UIKit

/// Le compte de frais à activer : son adresse **en entier** (c'est là qu'on envoie de l'argent), la copie, et ce qui
/// se passe ensuite. Montré pendant l'attente d'une naissance, avec ou sans carte, et sur le Wallet tant qu'il n'a
/// rien reçu.
struct FeeAccountFundingView: View {
    let address: String
    var isWaiting = true
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: ChimpSpacing.m) {
            Text("Send \(FeeAccount.activationXLM) XLM to activate your fee account")
                .chimpFont(.sheetTitle)
                .foregroundStyle(.chimpTextPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text("It pays the network fees of everything you do, usually around 0.01 XLM each. Once it holds 1 XLM or more above \(FeeAccount.activationXLM) XLM, the extra moves to your Main automatically.")
                .chimpFont(.bodyL)
                .foregroundStyle(.chimpTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            // Revue E : l'argent déjà dans ChimpDAO ne peut pas l'ouvrir (un envoi depuis le Main paie lui-même des
            // frais, et un transfert vers un compte qui n'existe pas encore ne le crée pas).
            Text("Send them from an exchange or another Stellar wallet: XLM already in your ChimpDAO account can't open it, because moving them needs this account first.")
                .chimpFont(.bodyM)
                .foregroundStyle(.chimpTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: address)
                .chimpFont(.address)
                .foregroundStyle(.chimpTextPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ChimpAddressPill(address: DrawerDetailView.shortAddress(address), isCopied: copied) {
                UIPasteboard.general.string = address
                copied = true
            }
            if isWaiting {
                HStack(spacing: ChimpSpacing.sm) {
                    ProgressView()
                    Text("Waiting for your XLM…")
                        .chimpFont(.bodyM)
                        .foregroundStyle(.chimpTextSecondary)
                }
            }
        }
    }
}

/// Le compte de frais à mettre en place, annoncé comme une mise à jour : rien ne part sans lui (chaque envoi, carte et
/// mise à jour le paie). « Later » laisse le bandeau du Wallet.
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
            Text("You now pay the network fees of what you do, usually around 0.01 XLM each, from a fee account that your passkey unlocks. Payments, cards and updates wait until it is set up and holds \(FeeAccount.activationXLM) XLM.")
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

/// Le bandeau du Wallet : le compte de frais à activer, ou qui baisse. Sa recharge part du Main, une Send ordinaire.
struct FeeAccountBanner: View {
    let status: FeeAccountStatus
    let onSetUp: () -> Void
    /// Après un échec : une passkey neuve sur cet iPhone, quand celles du Main n'y sont pas.
    let onNewPasskey: () -> Void
    let onRefill: (FeeAccountState) -> Void
    /// Un compte de frais vide alors que le Main a d'autres passkeys : l'une d'elles paie peut-être déjà ailleurs (un
    /// second téléphone, une autre passkey choisie à la connexion).
    var onOtherPasskey: (() -> Void)?
    var otherPasskeyNote: String?

    var body: some View {
        switch status {
        case .notSetUp(let problem):
            VStack(alignment: .leading, spacing: ChimpSpacing.sm) {
                Text("Set up your fee account")
                    .chimpFont(.sheetTitle)
                    .foregroundStyle(.chimpTextPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text("You pay the network fees of what you do, usually around 0.01 XLM each, from a fee account that your passkey unlocks. Set it up, then send it \(FeeAccount.activationXLM) XLM.")
                    .chimpFont(.bodyM)
                    .foregroundStyle(.chimpTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let problem {
                    ChimpNoticeBanner(text: "\(problem)", marker: .error)
                    ChimpButton("Make a passkey on this iPhone", kind: .secondary) { onNewPasskey() }
                }
                ChimpButton(problem == nil ? "Set up" : "Try my passkey again", kind: problem == nil ? .secondary : .link) { onSetUp() }
            }
        case .unfunded(let address):
            VStack(alignment: .leading, spacing: ChimpSpacing.sm) {
                FeeAccountFundingView(address: address, isWaiting: false)
                if let onOtherPasskey {
                    ChimpButton("Another of my passkeys already pays my fees", kind: .link) { onOtherPasskey() }
                }
                if let otherPasskeyNote {
                    ChimpFieldMessage(text: "\(otherPasskeyNote)", kind: .info)
                }
            }
        case .funded(let state) where !state.canPay:
            // La recharge depuis le Main est elle-même une transaction : elle ne passerait pas.
            FeeAccountFundingView(address: state.address, isWaiting: false)
        case .funded(let state) where state.isLow:
            VStack(alignment: .leading, spacing: ChimpSpacing.sm) {
                ChimpNoticeBanner(
                    text: "Your fee account has \(FeeAccount.xlm(state.spendable)) XLM left for fees. Refill it from your Main, or send XLM to it from anywhere.",
                    marker: .error
                )
                ChimpButton("Refill \(FeeAccount.xlm(state.refill)) XLM", kind: .secondary) { onRefill(state) }
            }
        case .funded:
            EmptyView()
        }
    }
}
