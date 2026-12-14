import SwiftUI

/// Contenu de la feuille « approchez la carte » (« Chimp Sign » dans la maquette), affichée **avant** le scan.
///
/// Elle accompagne la fenêtre NFC d'iOS (non personnalisable, sauf son texte) : quelle carte (le titre et sa vignette)
/// et ce qu'elle signe, rien d'autre. Ni le PIN ni « qui peut signer » : le titre le dit déjà. Les ViewModels ouvrent le scan tout seuls avec elle (`AutoScan`) ; « Scan my card »
/// sert à retaper après une annulation ou un échec. Aucun code NFC ici.
///
/// À présenter avec `.chimpSheet(isPresented:height: ChimpSize.cardTapSheetHeight, ...)`.
struct CardTapSheet: View {
    /// Nom de la carte qui doit signer (donnée locale, affichée telle quelle).
    let cardName: String
    /// Couleur de la carte attendue ; `nil` : n'importe laquelle des cartes du compte (vignette grise).
    let cardColor: ChimpCardColor?
    /// Clé de la carte si elle s'affiche avec le dessin de son NFT (`ChimpCardThumbnail.design`).
    var cardDesign: String?
    /// Badge sur la vignette (« NEW » pour la carte qu'on ajoute).
    var cardBadge: LocalizedStringKey?
    /// Libellé d'étape (« Last step », « Step 1 of 2 »), en majuscules.
    var stepLabel: LocalizedStringKey?
    /// Titre ; par défaut « Hold your <carte> card to your phone ».
    var title: LocalizedStringKey?
    /// Ce qu'on signe (« Paying Maya $25.00 »). Toujours montré avant la session NFC (règle 8).
    let what: LocalizedStringKey
    /// Session NFC en cours d'ouverture : le bouton affiche une roue et ne réagit plus.
    var isScanning = false
    /// L'app prépare encore ce que la carte va signer (réseau, avant la session NFC) : la fenêtre d'iOS n'est pas encore
    /// là, donc la feuille ne dit pas encore de poser la carte (demande de Barth du 2026-11-05).
    var isGettingReady = false
    /// Tap précédent raté, avant toute signature (carte refusée, carte retirée…) : message au-dessus du bouton.
    var problem: LocalizedStringKey?
    /// Texte technique de ce problème, repliable (« Technical details »).
    var problemDetails: String?
    let onScan: () -> Void
    /// Lien « Cancel » affiché seulement si une action est fournie.
    var onCancel: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            if let stepLabel {
                Text(stepLabel)
                    .chimpFont(.labelWide)
                    .textCase(.uppercase)
                    .foregroundStyle(.chimpTextSecondary)
            }
            Group {
                if isGettingReady {
                    Text("Getting ready…")
                } else {
                    Text(title ?? "Hold your \(cardName) card to your phone")
                }
            }
            .chimpFont(.sheetTitle)
            .padding(.top, ChimpSpacing.s)
            .accessibilityAddTraits(.isHeader)
            // Où poser la carte : la fenêtre NFC d'iOS le dit (alertMessage), le titre dit laquelle.
            if isGettingReady {
                Text("Checking with Stellar. Your phone will ask for your card in a moment.")
                    .chimpFont(.bodyS)
                    .foregroundStyle(.chimpTextSecondary)
                    .padding(.top, ChimpSpacing.xs)
            }

            Spacer(minLength: ChimpSpacing.s)
            Group {
                if isGettingReady {
                    VStack(spacing: ChimpSpacing.m) {
                        ChimpCardThumbnail(color: cardColor, design: cardDesign, badge: cardBadge)
                            .opacity(0.5)
                        ProgressView()
                            .controlSize(.large)
                    }
                } else {
                    ChimpNFCRings {
                        ChimpCardThumbnail(color: cardColor, design: cardDesign, badge: cardBadge)
                    }
                }
            }
            .accessibilityHidden(true)
            Spacer(minLength: ChimpSpacing.s)

            Text(what)
                .chimpFont(.body)
                .lineSpacing(4)
                .padding(.vertical, 13 + ChimpBorder.regular)
                .padding(.horizontal, ChimpSpacing.ml + 1 + ChimpBorder.regular)
                .frame(maxWidth: .infinity)
                .cartoonSurface(RoundedRectangle(cornerRadius: ChimpRadius.control), fill: Color(.chimpSurface))

            if let problem {
                VStack(alignment: .leading, spacing: ChimpSpacing.xxs) {
                    ChimpFieldMessage(text: problem, kind: .error)
                    if let problemDetails {
                        ChimpTechnicalDetails(details: problemDetails)
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.top, ChimpSpacing.s)
            }

            ChimpButton("Scan my card", isLoading: isScanning || isGettingReady, action: onScan)
                .padding(.top, ChimpSpacing.ml)

            if let onCancel {
                ChimpButton("Cancel", kind: .link, action: onCancel)
                    .padding(.top, ChimpSpacing.xs)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, ChimpSpacing.fullScreenMargin)
    }
}

private struct CardTapSheetPreview: View {
    @State private var isPresented = true
    var isGettingReady = false

    var body: some View {
        Color(.chimpBackground)
            .ignoresSafeArea()
            .chimpSheet(isPresented: $isPresented, height: ChimpSize.cardTapSheetHeight) {
                CardTapSheet(
                    cardName: "Jungle",
                    cardColor: .jungle,
                    stepLabel: "Last step",
                    what: "Paying Maya $25.00",
                    isGettingReady: isGettingReady,
                    onScan: {},
                    onCancel: { isPresented = false }
                )
            }
    }
}

#Preview("Carte") {
    CardTapSheetPreview()
}

#Preview("Préparation en cours") {
    CardTapSheetPreview(isGettingReady: true)
}

#Preview("Sombre") {
    CardTapSheetPreview()
        .preferredColorScheme(.dark)
}
