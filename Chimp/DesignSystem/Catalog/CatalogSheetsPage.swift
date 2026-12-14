#if DESIGN_CATALOG
import SwiftUI

/// Feuilles « approchez la carte » et PIN, présentées en vrai, dans les deux ordres.
struct CatalogSheetsPage: View {
    let settings: CatalogSettings

    @State private var isTapSheetPresented = false
    @State private var isPinSheetPresented = false
    @State private var isScanning = false
    @State private var isGettingReady = false
    @State private var blocksDismiss = false
    @State private var usesDesign = false
    @State private var pin = ""
    @State private var pinState = ChimpPinState.entering
    /// Démo seulement : dans l'app, les essais restants viennent de la réponse de la puce.
    @State private var demoTriesLeft = 3

    var body: some View {
        CatalogPage("Sheets", settings: settings) {
            Text("The card sheet is shown before the scan. \"Scan my card\" simulates a 2-second scan here: no NFC in the design system.")
                .chimpFont(.body)
                .foregroundStyle(.chimpTextSecondary)

            Toggle(isOn: $blocksDismiss) {
                Text("Block swipe to dismiss").chimpFont(.rowTitle)
            }

            VStack(alignment: .leading, spacing: ChimpSpacing.m) {
                CatalogSectionTitle("Card sheet")
                Toggle(isOn: $usesDesign) {
                    Text("Card shows its NFT design").chimpFont(.rowTitle)
                }
                ChimpButton("Card sheet", kind: .secondary, action: presentTapSheet)
                ChimpButton("Getting ready (4 s), then the tap", kind: .secondary) {
                    presentTapSheet()
                    isGettingReady = true
                    Task {
                        try? await Task.sleep(for: .seconds(4))
                        isGettingReady = false
                    }
                }
            }

            VStack(alignment: .leading, spacing: ChimpSpacing.m) {
                CatalogSectionTitle("PIN sheet")
                Text("Demo: 0000 is accepted. Any other PIN is refused, and the third refusal blocks the card.")
                    .chimpFont(.caption)
                    .foregroundStyle(.chimpTextSecondary)
                ChimpButton("PIN sheet (4 digits)", kind: .secondary) {
                    pin = ""
                    pinState = .entering
                    demoTriesLeft = 3
                    isPinSheetPresented = true
                }
            }
        }
        .chimpSheet(
            isPresented: $isTapSheetPresented,
            height: ChimpSize.cardTapSheetHeight,
            isDismissDisabled: blocksDismiss || isScanning || isGettingReady
        ) {
            CardTapSheet(
                cardName: "Jungle",
                cardColor: .jungle,
                cardDesign: usesDesign ? "art" : nil,
                stepLabel: "Last step",
                what: "Paying Maya $25.00",
                isScanning: isScanning,
                isGettingReady: isGettingReady,
                onScan: simulateScan,
                onCancel: { isTapSheetPresented = false }
            )
            .environment(\.chimpCardArt) { key in
                key == "art" ? UIImage(named: "CardArtSample").map { CardArt(image: $0, design: "Hamac") } : nil
            }
        }
        .chimpSheet(isPresented: $isPinSheetPresented, isDismissDisabled: blocksDismiss) {
            PinSheet(
                stepLabel: "Step 1 of 2 · PIN",
                title: "Jungle's PIN",
                subtitle: "Paying Maya $25.00",
                pin: $pin,
                length: 4,
                state: $pinState
            ) { typed in
                if typed == "0000" {
                    isPinSheetPresented = false
                    return
                }
                demoTriesLeft -= 1
                pinState = demoTriesLeft > 0 ? .wrong(triesLeft: demoTriesLeft) : .blocked
            }
        }
    }

    private func presentTapSheet() {
        isScanning = false
        isTapSheetPresented = true
    }

    private func simulateScan() {
        isScanning = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            isScanning = false
            isTapSheetPresented = false
        }
    }
}

#Preview {
    NavigationStack {
        CatalogSheetsPage(settings: CatalogSettings())
    }
}
#endif
