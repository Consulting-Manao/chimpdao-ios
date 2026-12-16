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
                    demo.screen
                        .toolbar(.hidden, for: .navigationBar)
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
    case setUpSheet, addPasskeyFunding, walletBanner, settingsNotSetUp, settingsUnfunded, settingsFunded, settingsCannotPay

    var id: String { rawValue }

    static let address = "GAAZI4TCR3TY5OJHCTJC2A4QSY6CJWJH5IAJTGKIN2ER7LBNVKOCCWN7"

    var title: LocalizedStringKey {
        switch self {
        case .setUpSheet: "Set up sheet (Wallet, at launch)"
        case .addPasskeyFunding: "Add a passkey · waiting for XLM"
        case .walletBanner: "Wallet banner · waiting for XLM"
        case .settingsNotSetUp: "Settings · not set up"
        case .settingsUnfunded: "Settings · waiting for XLM"
        case .settingsFunded: "Settings · ready"
        case .settingsCannotPay: "Settings · almost empty"
        }
    }

    @ViewBuilder
    var screen: some View {
        switch self {
        case .setUpSheet:
            FeeSetupSheet(onSetUp: {}, onCreate: {}, onLater: {})
                .frame(maxHeight: .infinity)
                .background(Color(.chimpBackground))
        case .addPasskeyFunding:
            // La revue de `PasskeyChangeFlowView` pendant l'attente : le même contenu, sans modèle.
            VStack(spacing: 0) {
                ChimpHeader(title: "Add a passkey", subtitle: "Main", onBack: {})
                ScrollView {
                    VStack(spacing: ChimpSpacing.m) {
                        FeeAccountFundingView(address: Self.address)
                        Text("Your passkey is saved. Once the XLM arrive, Main approves it.")
                            .chimpFont(.caption)
                            .foregroundStyle(.chimpTextSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, ChimpSpacing.xxl)
                    .padding(.top, ChimpSpacing.xl)
                }
            }
            .background(Color(.chimpBackground))
        case .walletBanner:
            ScrollView {
                FeeAccountBanner(status: .unfunded(Self.address), onSetUp: {}, onNewPasskey: {}, onRefill: { _ in }, onOtherPasskey: {})
                    .padding(.horizontal, ChimpSpacing.screenMargin)
                    .padding(.top, ChimpSpacing.xl)
            }
            .background(Color(.chimpBackground))
        case .settingsNotSetUp: settings(.notSetUp(problem: nil))
        case .settingsUnfunded: settings(.unfunded(Self.address))
        case .settingsFunded: settings(.funded(Self.state(balance: 48_000_000)))
        case .settingsCannotPay: settings(.funded(Self.state(balance: 11_000_000)))
        }
    }

    private static func state(balance: Int64) -> FeeAccountState {
        FeeAccountState(address: address, sequence: 1, balance: balance, subentries: 0, lastModifiedLedger: 1)
    }

    private func settings(_ status: FeeAccountStatus) -> some View {
        FeeAccountSettingsView(
            main: "", config: .testnet, status: status, isBusy: false,
            onSetUp: {}, onAnotherDevice: {}, onNewPasskey: {}, onRefill: { _ in }, onBack: {}
        )
    }
}
#endif
