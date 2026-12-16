#if DESIGN_CATALOG
import SwiftUI

/// Catalogue (Debug et Testing) : la mise en place du compte de frais, son financement, et Settings › Fee account dans
/// chaque état, avec une adresse d'exemple. Les boutons ne font rien.
struct FeeAccountCatalogPage: View {
    let settings: CatalogSettings

    var body: some View {
        CatalogPage("Fee account", settings: settings, scrolls: false) {
            List(FeeAccountDemo.allCases) { demo in
                NavigationLink {
                    FeeAccountDemoView(demo: demo)
                } label: {
                    Text(demo.title).chimpFont(.rowTitle).foregroundStyle(.chimpTextPrimary)
                }
                .listRowBackground(Color(.chimpSurface))
            }
            .scrollContentBackground(.hidden)
        }
    }
}

private enum FeeAccountDemo: String, CaseIterable, Identifiable {
    case setUpSheet, addPasskeyFunding, walletBanners, settingsNotSetUp, settingsSetUpFailed, settingsUnfunded, settingsFunded, settingsLow, settingsEmpty, close

    var id: String { rawValue }

    static let address = "GAAZI4TCR3TY5OJHCTJC2A4QSY6CJWJH5IAJTGKIN2ER7LBNVKOCCWN7"

    var title: LocalizedStringKey {
        switch self {
        case .setUpSheet: "Set up sheet (Wallet, at launch)"
        case .addPasskeyFunding: "Add a passkey · waiting for XLM"
        case .walletBanners: "Wallet banners"
        case .settingsNotSetUp: "Settings · not set up"
        case .settingsSetUpFailed: "Settings · set up failed"
        case .settingsUnfunded: "Settings · waiting for XLM"
        case .settingsFunded: "Settings · ready"
        case .settingsLow: "Settings · low"
        case .settingsEmpty: "Settings · empty"
        case .close: "Close fee account"
        }
    }

    @ViewBuilder
    func screen(onBack: @escaping () -> Void) -> some View {
        switch self {
        case .setUpSheet:
            FeeSetupSheet(onSetUp: {}, onLater: {})
                .frame(maxHeight: .infinity)
                .background(Color(.chimpBackground))
        case .addPasskeyFunding:
            // La revue de `PasskeyChangeFlowView` pendant l'attente : le même contenu, sans modèle.
            VStack(spacing: 0) {
                ChimpHeader(title: "Add a passkey", subtitle: "Main", onBack: onBack)
                ScrollView {
                    VStack(spacing: ChimpSpacing.m) {
                        FeeAccountFundingView(address: Self.address)
                        Text("Then Main approves your new passkey.")
                            .chimpFont(.caption)
                            .foregroundStyle(.chimpTextSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, ChimpSpacing.xxl)
                    .padding(.top, ChimpSpacing.xl)
                }
            }
            .background(Color(.chimpBackground))
        case .walletBanners:
            ScrollView {
                VStack(spacing: ChimpSpacing.l) {
                    FeeAccountBanner(status: .notSetUp(problem: nil), onOpen: {}, onReceive: {})
                    FeeAccountBanner(status: .unfunded(Self.address), onOpen: {}, onReceive: {})
                    FeeAccountBanner(status: .funded(Self.state(balance: 20_000_000)), onOpen: {}, onReceive: {})
                    FeeAccountBanner(status: .funded(Self.state(balance: 11_000_000)), onOpen: {}, onReceive: {})
                }
                .padding(.horizontal, ChimpSpacing.screenMargin)
                .padding(.top, ChimpSpacing.xl)
            }
            .background(Color(.chimpBackground))
        case .settingsNotSetUp: settings(.notSetUp(problem: nil), onBack: onBack)
        case .settingsSetUpFailed: settings(.notSetUp(problem: "The network didn't answer. Try again."), onBack: onBack)
        case .settingsUnfunded: settings(.unfunded(Self.address), onBack: onBack)
        case .settingsFunded: settings(.funded(Self.state(balance: 48_000_000)), onBack: onBack)
        case .settingsLow: settings(.funded(Self.state(balance: 20_000_000)), onBack: onBack)
        case .settingsEmpty: settings(.funded(Self.state(balance: 11_000_000)), onBack: onBack)
        case .close: FeeAccountCloseView(balance: 48_000_000, onClose: { _ in throw FeeAccountError.notAnAddress }, onBack: onBack)
        }
    }

    private static func state(balance: Int64) -> FeeAccountState {
        FeeAccountState(address: address, sequence: 1, balance: balance, subentries: 0, lastModifiedLedger: 1)
    }

    private func settings(_ status: FeeAccountStatus, onBack: @escaping () -> Void) -> some View {
        FeeAccountSettingsView(
            status: status, isBusy: false, onSetUp: {}, onNewPasskey: {}, onRefill: { _ in }, onReceive: {}, onClose: {}, onRefresh: {},
            onBack: onBack
        )
    }
}

/// Une démo en plein écran ; son bouton retour revient à la liste.
private struct FeeAccountDemoView: View {
    let demo: FeeAccountDemo
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        demo.screen { dismiss() }
            .toolbar(.hidden, for: .navigationBar)
    }
}
#endif
