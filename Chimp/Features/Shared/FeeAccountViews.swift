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
            Text("It pays your network fees. Send from an exchange or another Stellar wallet: XLM already in ChimpDAO can't open it.")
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
            Text("Your network fees now come from a fee account that your passkey unlocks. Payments, cards and updates wait until it holds \(FeeAccount.activationXLM) XLM.")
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

/// Settings › Fee account : le compte de frais du Main ouvert, à gérer à la main. L'état et les actions sont ceux du
/// Wallet (`MainTabView`) ; la page lit seulement de quelle passkey il vient.
struct FeeAccountSettingsView: View {
    let main: String
    let config: ChimpNetworkConfig
    let status: FeeAccountStatus?
    let isBusy: Bool
    let onSetUp: () -> Void
    /// La feuille complète, « un appareil proche » compris : une passkey du Main qui n'est que sur un autre appareil.
    let onAnotherDevice: () -> Void
    let onNewPasskey: () -> Void
    let onRefill: (FeeAccountState) -> Void
    var onOtherPasskey: (() -> Void)?
    var otherPasskeyNote: String?
    let onBack: () -> Void
    /// La passkey dont vient la graine de ce téléphone, nommée comme sur la page de Main, et si le Main la liste encore.
    @State private var source: (tail: String?, listed: Bool)?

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
        .task(id: status) {
            guard let credential = FeeKeyStore.credential(for: main),
                  let listed = try? await ChimpAccountClient(client: SorobanClient(config: config), config: config).listedPasskeys(account: main)
            else { return source = nil }
            let key = listed.first { $0.credentialID == credential }?.publicKey
            source = (key.map(MainPasskeysSection.tail), key != nil)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch status {
        case nil:
            ProgressView().frame(maxWidth: .infinity)
        case .notSetUp(let problem):
            Text("This iPhone doesn't have your fee account yet. Unlock it with a passkey of Main, or make a passkey here: it comes with its own fee account.")
                .chimpFont(.bodyM)
                .foregroundStyle(.chimpTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem { ChimpNoticeBanner(text: "\(problem)", marker: .error) }
            VStack(spacing: 11) {
                ChimpButton("Use my passkey", isLoading: isBusy, action: onSetUp)
                ChimpButton("Create a passkey on this iPhone", kind: .secondary, action: onNewPasskey)
                ChimpButton("Use a passkey from another device", kind: .link, action: onAnotherDevice)
            }
            .disabled(isBusy)
        case .unfunded(let address):
            FeeAccountFundingView(address: address)
            details(nil)
            if let onOtherPasskey {
                ChimpButton("Another of my passkeys already pays my fees", kind: .link, action: onOtherPasskey)
            }
            if let otherPasskeyNote { ChimpFieldMessage(text: "\(otherPasskeyNote)", kind: .info) }
        case .funded(let state):
            FeeAccountAddressView(address: state.address)
                .frame(maxWidth: .infinity)
            details(state)
            if state.canPay, state.refill > 0 {
                ChimpButton("Refill \(FeeAccount.xlm(state.refill)) XLM from Main", kind: .secondary) { onRefill(state) }
            } else if !state.canPay {
                // La recharge depuis le Main est elle-même une transaction : elle ne passerait pas.
                ChimpNoticeBanner(text: "Almost nothing is left for fees. Send XLM to it from an exchange or another Stellar wallet.", marker: .error)
            }
            Text("Once it holds \(FeeAccount.xlm(FeeAccount.sweepAtLeast)) XLM or more above \(FeeAccount.xlm(FeeAccount.keep)) XLM, the extra moves to your Main on its own.")
                .chimpFont(.caption)
                .foregroundStyle(.chimpTextSecondary)
        }
    }

    @ViewBuilder
    private func details(_ state: FeeAccountState?) -> some View {
        if state != nil || source != nil {
            ChimpGroupedBox {
                if let state {
                    row("Balance", "\(FeeAccount.xlm(state.balance)) XLM")
                    row("Available for fees", "\(FeeAccount.xlm(max(0, state.spendable))) XLM")
                }
                if let source {
                    row("Unlocked by", source.tail.map { String(localized: "Passkey \($0)") } ?? String(localized: "A passkey no longer on Main"))
                }
            }
            if source?.listed == false {
                // Sans sa passkey sur le Main, aucun autre téléphone ni une réinstallation ne retrouve ce compte.
                ChimpFieldMessage(text: "Only this iPhone can use this fee account: its passkey is no longer on Main.", kind: .info)
            }
        }
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        ChimpSettingsControlRow(title: title) {
            Text(verbatim: value)
                .chimpFont(.captionS)
                .foregroundStyle(.chimpTextSecondary)
        }
    }
}
