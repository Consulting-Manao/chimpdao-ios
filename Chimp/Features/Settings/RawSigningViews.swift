import stellarsdk
import SwiftUI
import UniformTypeIdentifiers

/// Réglages › Sign a transaction : un ViewModel neuf à chaque ouverture.
struct RawSigningScreen: View {
    @State private var model: RawSigningModel
    let onExit: () -> Void

    init(model: @autoclosure () -> RawSigningModel, onExit: @escaping () -> Void) {
        _model = State(initialValue: model())
        self.onExit = onExit
    }

    var body: some View {
        RawSigningView(model: model, onExit: onExit)
            .toolbar(.hidden, for: .navigationBar)
    }
}

/// Non dessiné. Trois écrans : la transaction collée ou scannée ; ce que la carte signe, lu dans la transaction (chaque
/// appel de l'arbre, adresses en entier) ; la transaction signée, rendue en texte et en QR quand elle y tient.
struct RawSigningView: View {
    @Bindable var model: RawSigningModel
    let onExit: () -> Void
    @State private var isScanning = false
    @State private var copyCount = 0

    var body: some View {
        VStack(spacing: 0) {
            ChimpHeader(title: "Sign a transaction", subtitle: "For another Stellar app", onBack: back)
            ScrollView {
                VStack(alignment: .leading, spacing: ChimpSpacing.m) {
                    switch model.stage {
                    case .input, .reading: input
                    case .review, .signing: review
                    case .signed(let envelope): signed(envelope)
                    }
                }
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.vertical, ChimpSpacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
            bottomBar
                .padding(.horizontal, ChimpSpacing.xxl)
                .padding(.vertical, ChimpSpacing.l)
        }
        .background(Color(.chimpBackground))
        .blocksSwipeBack(model.isScanning)
        .fullScreenCover(isPresented: $isScanning) {
            QRScannerScreen(title: "Scan the transaction", subtitle: "Point at the QR code the other app shows.") { code in
                isScanning = false
                Task { await model.scanned(code) }
            } onCancel: {
                isScanning = false
            }
        }
        .chimpSheet(
            isPresented: Binding(get: { model.isSheetPresented }, set: { if !$0 { model.cancelSigning() } }),
            height: model.stage == .signing(.pin) ? ChimpSize.sheetHeight : ChimpSize.cardTapSheetHeight,
            isDismissDisabled: model.isScanning
        ) {
            signingSheet
        }
        .sensoryFeedback(.success, trigger: copyCount)
    }

    private func back() {
        switch model.stage {
        case .input, .signed: onExit()
        case .reading, .signing: break
        case .review: model.startOver()
        }
    }

    // MARK: Saisie

    @ViewBuilder
    private var input: some View {
        Text("Another app (Stellar Lab, a wallet…) made a transaction that needs your account's approval. A card signs it here, and you hand it back to that app, which pays the fees and sends it.")
            .chimpFont(.bodyS)
            .foregroundStyle(.chimpTextSecondary)
        TextField("Transaction (XDR or web+stellar:tx link)", text: $model.text, axis: .vertical)
            .chimpFont(.mono)
            .lineLimit(4...10)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(ChimpSpacing.sm)
            .cartoonSurface(RoundedRectangle(cornerRadius: ChimpRadius.key), fill: Color(.chimpSurface))
            .disabled(model.stage == .reading)
        HStack(spacing: ChimpSpacing.sm) {
            ChimpButton("Paste", kind: .secondary) {
                model.text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            ChimpButton("Scan a QR code", kind: .secondary) { isScanning = true }
        }
        .disabled(model.stage == .reading)
        if let refusal = model.refusal {
            VStack(alignment: .leading, spacing: ChimpSpacing.xxs) {
                ChimpFieldMessage(text: "\(refusal)", kind: .error)
                if let details = model.technicalDetails { ChimpTechnicalDetails(details: details) }
            }
        }
    }

    // MARK: Revue

    @ViewBuilder
    private var review: some View {
        if let plan = model.plan {
            Text("What your card signs")
                .chimpFont(.displayS)
                .foregroundStyle(.chimpTextPrimary)
                .accessibilityAddTraits(.isHeader)
            ChimpDetailList(items: [
                ChimpDetailItem(
                    id: "network", label: "Signs for",
                    value: model.namesItsNetwork ? model.network.shortName : String(localized: "\(model.network.shortName) (the transaction doesn't name a network)")
                ),
                ChimpDetailItem(id: "account", label: "Account", value: plan.account, isMonospaced: true),
            ] + Self.calls(plan.entry.rootInvocation).enumerated().flatMap { index, node in [
                ChimpDetailItem(id: "call\(index)", label: index == 0 ? "Calls" : "Inside it, calls", value: node.call, isMonospaced: true),
                ChimpDetailItem(id: "contract\(index)", label: "On contract", value: node.contract, isMonospaced: true),
            ] })
            Text(model.isAccountKnown
                 ? LocalizedStringKey("One of your accounts on this phone. Any of its cards can sign.")
                 : "This phone doesn't know this account. Only one of its cards can sign.")
                .chimpFont(.caption)
                .foregroundStyle(.chimpTextSecondary)
            Text("Then")
                .chimpFont(.displayS)
                .foregroundStyle(.chimpTextPrimary)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, ChimpSpacing.s)
            ChimpDetailList(items: [
                ChimpDetailItem(id: "source", label: "Sends it and pays the fees", value: plan.source, isMonospaced: true),
            ] + plan.stillNeeded.map { ChimpDetailItem(id: $0, label: "Must also sign", value: $0, isMonospaced: true) })
            Text("Your card's signature works for about \(Self.validMinutes) minutes. Nothing leaves this phone: you hand the transaction back yourself.")
                .chimpFont(.caption)
                .foregroundStyle(.chimpTextSecondary)
        }
    }

    /// Chaque appel de l'arbre, en profondeur, et son contrat en entier, sur deux lignes de la revue. Le texte venu de la
    /// transaction est échappé : un saut de ligne dans un argument ne peut pas imiter une ligne de la revue. (Un
    /// déploiement n'arrive jamais ici : le cœur le refuse.)
    static func calls(_ node: SorobanAuthorizedInvocationXDR) -> [(call: String, contract: String)] {
        guard case .contractFn(let call) = node.function else { return [] }
        let this = (
            call: "\(escaped(call.functionName))(\(call.args.map { describe($0) }.joined(separator: ", ")))",
            contract: (try? call.contractAddress.toStrKey()) ?? "?"
        )
        return [this] + node.subInvocations.flatMap { calls($0) }
    }

    /// Sauts de ligne, guillemets et caractères de contrôle échappés, sans les guillemets autour.
    static func escaped(_ text: String) -> String { String(String(reflecting: text).dropFirst().dropLast()) }

    /// Une valeur lisible ; ce qui n'a pas de forme simple est montré en XDR, jamais caché.
    static func describe(_ value: SCValXDR) -> String {
        switch value {
        case .bool(let bool): "\(bool)"
        case .u32(let number): "\(number)"
        case .i32(let number): "\(number)"
        case .u64(let number), .timepoint(let number), .duration(let number): "\(number)"
        case .i64(let number): "\(number)"
        case .u128: ContractArgument.uint128(value).map { "\($0)" } ?? "?"
        case .i128: ContractArgument.int128(value).map { "\($0)" } ?? "?"
        case .bytes(let bytes): "0x\(bytes.hexString)"
        case .string(let string): String(reflecting: string)
        case .symbol(let symbol): escaped(symbol)
        case .address(let address): (try? address.toStrKey()) ?? "?"
        case .vec(let items): "[\((items ?? []).map { describe($0) }.joined(separator: ", "))]"
        case .map(let entries): "{\((entries ?? []).map { "\(describe($0.key)): \(describe($0.val))" }.joined(separator: ", "))}"
        default: (try? XDREncoder.encode(value)).map { Data($0).base64EncodedString() } ?? "?"
        }
    }

    static var validMinutes: Int { Int(SorobanAuth.expirationLedgers) * 5 / 60 }

    // MARK: Rendu

    @ViewBuilder
    private func signed(_ envelope: String) -> some View {
        Text("Signed. Hand it back.")
            .chimpFont(.displayS)
            .foregroundStyle(.chimpTextPrimary)
            .accessibilityAddTraits(.isHeader)
        Text("Give this to the app that made the transaction. It pays the fees and sends it within about \(Self.validMinutes) minutes. Nothing was sent from here.")
            .chimpFont(.bodyS)
            .foregroundStyle(.chimpTextSecondary)
        if ChimpQRCode.matrix(for: envelope) != nil {
            ChimpQRCode(message: envelope)
                .frame(maxWidth: .infinity)
        }
        Text(verbatim: envelope)
            .chimpFont(.mono)
            .foregroundStyle(.chimpTextPrimary)
            .textSelection(.enabled)
            .padding(ChimpSpacing.sm)
            .cartoonSurface(RoundedRectangle(cornerRadius: ChimpRadius.key), fill: Color(.chimpSurface))
        HStack(spacing: ChimpSpacing.sm) {
            ChimpButton("Copy", kind: .secondary) {
                // Une transaction signée ne traîne pas dans le presse-papiers : elle s'en efface après dix minutes.
                UIPasteboard.general.setItems([[UTType.plainText.identifier: envelope]], options: [.expirationDate: Date.now.addingTimeInterval(600), .localOnly: true])
                copyCount += 1
                AccessibilityNotification.Announcement(String(localized: "Transaction copied")).post()
            }
            ShareLink(item: envelope) {
                Text("Share").chimpFont(.buttonSecondary).frame(maxWidth: .infinity, minHeight: ChimpSize.minimumTouchTarget)
            }
            .buttonStyle(ChimpPressableStyle())
        }
    }

    // MARK: Barre du bas

    @ViewBuilder
    private var bottomBar: some View {
        switch model.stage {
        case .input, .reading:
            ChimpButton("Check it", isLoading: model.stage == .reading) { Task { await model.read() } }
                .disabled(model.text.isEmpty || model.stage == .reading)
        case .review, .signing:
            VStack(spacing: ChimpSpacing.sm) {
                Text("Check every line. A signed transaction can move money.")
                    .chimpFont(.caption)
                    .foregroundStyle(.chimpTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ChimpButton("Sign with a card", action: model.approve)
                ChimpButton("Start over", kind: .link, action: model.startOver)
            }
        case .signed:
            VStack(spacing: ChimpSpacing.sm) {
                ChimpButton("Done", action: onExit)
                ChimpButton("Sign another", kind: .link, action: model.startOver)
            }
        }
    }

    // MARK: Feuilles

    @ViewBuilder
    private var signingSheet: some View {
        switch model.stage {
        case .signing(.pin):
            PinSheet(
                title: pinTitle,
                subtitle: "Signing for another app",
                pin: $model.pin,
                length: RawSigningModel.pinLength,
                state: $model.pinState,
                onCancel: model.cancelSigning,
                onComplete: model.pinEntered
            )
        case .signing(let step):
            CardTapSheet(
                cardName: model.cardName ?? "",
                cardColor: nil,
                stepLabel: step == .tapToSign ? "Last step · Tap" : nil,
                title: step == .tapToSign ? "Tap the same card again" : "Tap a card of this account",
                what: "Signing for another app. Nothing is sent.",
                isScanning: model.isScanning,
                problem: model.tapIssue.map { Self.message(for: $0) },
                problemDetails: model.tapIssue == nil ? nil : model.technicalDetails,
                onScan: { Task { await model.scanCard() } },
                onCancel: model.isScanning ? nil : { model.cancelSigning() }
            )
        default:
            EmptyView()
        }
    }

    private var pinTitle: LocalizedStringKey {
        if let name = model.cardName { return "\(name)'s PIN" }
        return "Your card's PIN"
    }

    static func message(for issue: RawSigningModel.TapIssue) -> LocalizedStringKey {
        switch issue {
        case .card(let kind): CardReadingView.message(for: kind)
        case .notOnThisAccount: "This card can't sign for this account. It got no PIN and signed nothing."
        case .other(let message): "\(message)"
        }
    }
}
