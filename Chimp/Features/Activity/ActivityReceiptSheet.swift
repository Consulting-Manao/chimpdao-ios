import SwiftUI

/// Détail d'un mouvement (maquette I1.1d, « Details — mix: I1 slip + printed receipt ») : le reçu imprimé, l'adresse de
/// l'autre partie copiable, puis « Pay again » (envoi), « Send back » (paiement reçu) ou « Swap again » (swap), et
/// « Share ». `onAgain` reçoit l'action du bouton ; l'écran qui ouvre le reçu dit ce qu'il en fait.
struct ActivityReceiptSheet: View {
    let receipt: ActivityReceipt
    let model: ActivityViewModel
    let onAgain: (ReceiptAgain) -> Void

    /// La feuille (`chimpSheet(fitsContent:)`) fait défiler le contenu s'il dépasse l'écran.
    var body: some View {
        ActivityReceiptContent(receipt: receipt, model: model, onAgain: onAgain)
            .padding(.horizontal, ChimpSpacing.xxl)
            .padding(.top, ChimpSpacing.xs)
    }
}

/// Le reçu et ses boutons, sans la vue défilante.
struct ActivityReceiptContent: View {
    /// « Swap again » et « See my position » seulement si Swap et Grow sont allumés sur ce réseau.
    @Environment(\.chimpFeatures) private var features
    let receipt: ActivityReceipt
    let model: ActivityViewModel
    let onAgain: (ReceiptAgain) -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.chimpHidesAmounts) private var hidesAmounts

    var body: some View {
        VStack(spacing: ChimpSpacing.ml) {
            slip
            if let protocols = receipt.vaultProtocols {
                // I1g.1, I1g.2 : où va l'argent et l'avertissement, sur chaque reçu du vault.
                ChimpVaultNotice(asset: receipt.vaultAsset ?? "XLM", protocols: protocols)
            }
            if receipt.stamp == .tiny {
                ChimpNoticeBanner(text: "Tiny payments can come from strangers whose address looks like one you know. Check the whole address before you pay it.")
            }
            buttons
        }
        .sensoryFeedback(.success, trigger: model.copyCount)
        .onChange(of: model.copyCount) {
            switch model.copied {
            case .address: AccessibilityNotification.Announcement(String(localized: "Address copied")).post()
            case .hash, nil: AccessibilityNotification.Announcement(String(localized: "Transaction copied")).post()
            }
        }
    }

    private var slip: some View {
        ChimpReceiptSlip(
            header: receipt.header, number: receipt.number, title: receipt.title, total: receipt.total,
            totalColor: receipt.totalTone == .positive ? Color(.chimpStampReceived) : Color(.chimpTicketInk),
            stamp: receipt.stamp.text, stampColor: receipt.stamp.color,
            stampAmounts: receipt.stampAmounts.map { ($0.text, $0.tone == .positive ? Color(.chimpStampReceived) : Color(.chimpTicketInk)) },
            onExplorer: receipt.explorerURL.map { url in { openURL(url) } }
        ) {
            ForEach(receipt.lines) { line in
                if let counterparty = receipt.counterparty, counterparty.lineID == line.id {
                    ChimpReceiptLine(label: line.label) {
                        value(line.value)
                            .accessibilityLabel(Text(verbatim: counterparty.address))
                    } accessory: {
                        copyButton(copied: model.copied == .address(counterparty.address), label: Text("Copy the address")) {
                            model.copyAddress(counterparty.address)
                        }
                    }
                } else {
                    ChimpReceiptLine(label: line.label) { value(line.isAmount ? masked(line.value) : line.value) }
                }
            }
            ChimpReceiptLine(label: "Tx") {
                Text(receipt.shortHash)
                    .accessibilityLabel(Text("Transaction \(receipt.hash)"))
            } accessory: {
                copyButton(copied: model.copied == .hash(receipt.hash), label: Text("Copy the transaction")) {
                    model.copyHash(receipt.hash)
                }
            }
        }
    }

    /// Un montant du reçu, « **** » si l'œil est fermé.
    private func masked(_ value: ActivityReceipt.Line.Value) -> ActivityReceipt.Line.Value {
        switch value {
        case .text(let text): .text(ChimpPrivacy.amount(text, hidden: hidesAmounts))
        case .positive(let text): .positive(ChimpPrivacy.amount(text, hidden: hidesAmounts))
        case .drawer: value
        }
    }

    @ViewBuilder
    private func value(_ value: ActivityReceipt.Line.Value) -> some View {
        switch value {
        case .text(let text):
            Text(text)
        case .positive(let text):
            Text(text).foregroundStyle(Color(.chimpStampReceived))
        case .drawer(let name, let swatch):
            HStack(spacing: 6) {
                switch swatch {
                case .main: ChimpReceiptSwatch(color: Color(.chimpAccent))
                case .card(let color): ChimpReceiptSwatch(color: color.fill)
                }
                Text(name)
            }
        }
    }

    private func copyButton(copied: Bool, label: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(copied ? "Copied!" : "Copy")
                .chimpFont(.receiptLink)
                .foregroundStyle(Color(.chimpTicketInk))
                .padding(.horizontal, 9)
                .padding(.vertical, 1)
                .overlay { Capsule().strokeBorder(Color(.chimpTicketInk), lineWidth: ChimpBorder.thin) }
                .frame(minHeight: ChimpSize.minimumTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChimpPressableStyle())
        .accessibilityLabel(copied ? Text("Copied!") : label)
    }

    @ViewBuilder
    private var buttons: some View {
        if let again = receipt.again, again.isOffered(features) {
            HStack(spacing: ChimpSpacing.sm) {
                ChimpButton(again.title) { onAgain(again) }
                share.frame(width: 96)
            }
        } else {
            share
        }
    }

    private var share: some View {
        ShareLink(item: receipt.shareText) {
            Text("Share").frame(maxWidth: .infinity)
        }
        .buttonStyle(ChimpButtonStyle(kind: .secondary, raised: true))
    }
}
