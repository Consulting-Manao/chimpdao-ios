#if DESIGN_CATALOG
import SwiftUI

/// Catalogue (Debug et Testing) : Grow factice (F1 à F8), avec chaque état choisi d'avance. Les cartes, le tap et l'ordre
/// PIN / tap sont ceux de la page « Send ».
struct GrowCatalogPage: View {
    let settings: CatalogSettings
    @State private var scenario = MockVaultService.Scenario.normal
    @State private var resultScenario = MockSendService.ResultScenario.sent
    @State private var isShowingDemo = false

    var body: some View {
        CatalogPage("Grow", settings: settings, scrolls: false) {
            List {
                Section {
                    Picker(selection: $scenario) {
                        ForEach(MockVaultService.Scenario.allCases) { scenario in
                            Text(verbatim: scenario.title).tag(scenario)
                        }
                    } label: {
                        Text("Vault").chimpFont(.rowTitle)
                    }
                    Picker(selection: $resultScenario) {
                        ForEach(MockSendService.ResultScenario.allCases) { scenario in
                            Text(verbatim: scenario.rawValue).tag(scenario)
                        }
                    } label: {
                        Text("Result").chimpFont(.rowTitle)
                    }
                } header: {
                    Text("Mock data")
                } footer: {
                    Text("Only for the Grow opened here. The Grow tab puts money in the real testnet vault.")
                }
                .listRowBackground(Color(.chimpSurface))

                Section("Try it") {
                    Button {
                        isShowingDemo = true
                    } label: {
                        Text(verbatim: "Open Grow (F1)").chimpFont(.rowTitle)
                    }
                }
                .listRowBackground(Color(.chimpSurface))
            }
            .scrollContentBackground(.hidden)
        }
        .fullScreenCover(isPresented: $isShowingDemo) {
            GrowDemoRoot(service: Self.service(scenario, result: resultScenario)) { isShowingDemo = false }
                .catalogOverrides(settings)
        }
    }

    static func service(_ scenario: MockVaultService.Scenario, result: MockSendService.ResultScenario = .sent) -> MockVaultService {
        let service = MockVaultService(scenario: scenario, cardSetup: SendMockSettings.cardSetup, resultScenario: result)
        service.send.tapScenario = SendMockSettings.tapScenario
        return service
    }
}

/// L'onglet Grow sur un service factice : F1, F2, F6, puis les parcours F3 / F7 et leurs issues.
struct GrowDemoRoot: View {
    let service: MockVaultService
    let onClose: () -> Void
    @State private var model: GrowModel
    @State private var path: [GrowRoute]

    let lendingService: MockLendingService
    let sentoraService = MockLendingService(scenario: .noPosition, cardSetup: SendMockSettings.cardSetup, mark: .sentora)

    init(
        service: MockVaultService, savings: MockSavingsService.Scenario = .normal, lending: MockLendingService.Scenario = .noPosition,
        start: [GrowRoute] = [], onClose: @escaping () -> Void
    ) {
        self.service = service
        self.onClose = onClose
        let lendingService = MockLendingService(scenario: lending, cardSetup: SendMockSettings.cardSetup)
        self.lendingService = lendingService
        _model = State(initialValue: GrowModel(
            service: service, savingsService: MockSavingsService(scenario: savings), lendingServices: [.xoxno: lendingService],
            sentoraService: sentoraService, priceOracle: MockPriceOracle(), history: MemoryPotHistoryStore(),
            rateReader: MockGrowRates()
        ))
        _path = State(initialValue: start)
    }

    var body: some View {
        NavigationStack(path: $path) {
            GrowView(model: model) { path.append($0) }
                .toolbar(.hidden, for: .navigationBar)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ChimpButton("Close the demo", kind: .link, action: onClose).padding(ChimpSpacing.bottomBar)
                }
                .navigationDestination(for: GrowRoute.self) { route in
                    destination(route).toolbar(.hidden, for: .navigationBar)
                }
        }
        .environment(\.chimpPotRates, model.rates)
    }

    @ViewBuilder
    private func destination(_ route: GrowRoute) -> some View {
        switch route {
        case .pot(let mark, let address):
            PotView(
                model: model, mark: mark, drawerAddress: address, onBack: pop,
                onAdd: { path.append(MainTabView.addRoute(mark, drawerID: $0)) },
                onTakeOut: { path.append(MainTabView.takeOutRoute(mark, drawerID: $0)) },
                onSwap: { path.append(.swap($0)) }
            )
        case .deposit(let drawerID):
            VaultFlowRoot(service: service, action: .deposit, drawerID: drawerID, onSeePosition: showPosition, onExit: pop)
        case .withdraw(let drawerID):
            VaultFlowRoot(service: service, action: .withdraw, drawerID: drawerID, onSeePosition: showPosition, onExit: pop)
        case .swap(let prefill):
            SwapFlowRoot(service: MockSwapService(), prefill: prefill, onExit: pop)
        case .lendingDeposit(let mark, let drawerID):
            VaultFlowRoot(service: lendingService, action: .deposit, drawerID: drawerID, onSeePosition: { path = [.pot(mark, drawerAddress: $0)] }, onExit: pop)
        case .lendingWithdraw(let mark, let drawerID):
            VaultFlowRoot(service: lendingService, action: .withdraw, drawerID: drawerID, onSeePosition: { path = [.pot(mark, drawerAddress: $0)] }, onExit: pop)
        case .sentoraDeposit(let drawerID):
            VaultFlowRoot(service: sentoraService, action: .deposit, drawerID: drawerID, onSeePosition: { path = [.pot(.sentora, drawerAddress: $0)] }, onExit: pop)
        case .sentoraWithdraw(let drawerID):
            VaultFlowRoot(service: sentoraService, action: .withdraw, drawerID: drawerID, onSeePosition: { path = [.pot(.sentora, drawerAddress: $0)] }, onExit: pop)
        case .solvDeposit:
            // La démo n'a pas de Solv factice : son pot n'y apparaît pas.
            EmptyView()
        }
    }

    private func pop() {
        if !path.isEmpty { path.removeLast() }
    }

    private func showPosition(_ address: String) {
        path = [.pot(.defindex, drawerAddress: address)]
    }
}

/// Lancement direct de Grow factice (Debug et Testing), pour les captures et les essais :
/// `xcrun simctl launch <appareil> com.consulting-manao.chimp -vaultDemo lentOut` (un scénario du vault ; suffixes
/// `:deposit`, `:withdraw`, `:position` ou `:savings` pour ouvrir directement cet écran). Les CETES :
/// `-savingsDemo frozen` (un scénario de `MockSavingsService`). Sans l'argument : rien.
struct VaultDemoLaunch: ViewModifier {
    @State private var argument = UserDefaults.standard.string(forKey: "vaultDemo") ?? UserDefaults.standard.string(forKey: "lendingDemo").map { _ in "normal" }
    /// Prêt XOXNO (phase 7) : `-lendingDemo lentOut` (un scénario de `MockLendingService`) ; suffixes
    /// `:lendingPosition`, `:lendingDeposit`, `:lendingWithdraw` pour ouvrir directement cet écran.
    private let lending = UserDefaults.standard.string(forKey: "lendingDemo")
    private let savings = UserDefaults.standard.string(forKey: "savingsDemo").flatMap(MockSavingsService.Scenario.init(rawValue:)) ?? .normal

    func body(content: Content) -> some View {
        content.overlay {
            if argument != nil {
                let parts = (argument ?? "normal").split(separator: ":").map(String.init)
                let scenario = MockVaultService.Scenario(rawValue: parts.first ?? "normal") ?? .normal
                let lendingParts = (lending ?? "noPosition").split(separator: ":").map(String.init)
                let lendingScenario = MockLendingService.Scenario(rawValue: lendingParts.first ?? "noPosition") ?? .noPosition
                GrowDemoRoot(
                    service: GrowCatalogPage.service(scenario, result: SendMockSettings.resultScenario), savings: savings, lending: lendingScenario,
                    start: Self.start(lending == nil ? parts.dropFirst().first : lendingParts.dropFirst().first)
                ) {
                    argument = nil
                }
                    .background(Color(.chimpBackground))
            }
        }
    }

    private static func start(_ screen: String?) -> [GrowRoute] {
        switch screen {
        case "deposit": [.deposit(drawerID: nil)]
        case "withdraw": [.withdraw(drawerID: "main")]
        case "position": [.pot(.defindex, drawerAddress: MockReceiveDataSource.mainAddress)]
        case "savings": [.pot(.etherfuse, drawerAddress: MockReceiveDataSource.mainAddress)]
        case "lendingPosition": [.pot(.xoxno, drawerAddress: MockReceiveDataSource.mainAddress)]
        case "lendingDeposit": [.lendingDeposit(.xoxno, drawerID: nil)]
        case "lendingWithdraw": [.lendingWithdraw(.xoxno, drawerID: "main")]
        default: []
        }
    }
}

private extension MockVaultService.Scenario {
    var title: String {
        switch self {
        case .normal: "A position in Main"
        case .noPosition: "Nothing growing yet"
        case .vaultUnavailable: "DeFindex isn't answering"
        case .priceMovesBeforeSigning: "The vault moves before signing"
        case .implausible: "Implausible value (blocked)"
        case .lentOut: "Lent out on Blend: 30 XLM available"
        }
    }
}
#endif
