import SwiftUI

/// Icône d'un tiroir : le logo pour Main, une petite carte pour le wallet d'une carte : sa couleur, ou le dessin de son NFT
/// quand son propriétaire l'a choisi (`design` : la clé publique de la carte, comme `ChimpCard.cardKey`).
enum ChimpDrawerIcon: Equatable {
    case main
    case card(ChimpCardColor, design: String? = nil)
    /// Le compte de frais : un compte classique, pas un tiroir de Main.
    case fees
}

/// Dessin de l'icône d'un tiroir, dans un cadre de la taille demandée.
struct ChimpDrawerIconView: View {
    let icon: ChimpDrawerIcon
    let size: CGSize
    var border: CGFloat = ChimpBorder.regular
    var cornerRadius: CGFloat = 7

    @Environment(\.chimpCardArtStore) private var cardArtStore

    var body: some View {
        Group {
            switch icon {
            case .main:
                Image(.tileLogo)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size.width)
            case .fees:
                Image(systemName: "fuelpump.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.chimpTextPrimary)
                    .frame(width: size.width * 0.6)
            case .card(let color, let design):
                let shape = RoundedRectangle(cornerRadius: cornerRadius)
                // Tant que le dessin n'est pas arrivé, la carte garde sa couleur (comme `ChimpCard`).
                Group {
                    if let art = design.flatMap({ cardArtStore?.art(forKey: $0) }) {
                        Image(uiImage: art.image).resizable().scaledToFill()
                    } else {
                        color.fill
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(shape)
                .overlay { shape.strokeBorder(Color(.chimpOutline), lineWidth: border) }
            }
        }
        .frame(width: size.width, height: size.height)
        .accessibilityHidden(true)
    }
}

/// Icône d'un tiroir dans une case carrée, pour que les noms s'alignent d'une ligne à l'autre : la carte au format
/// d'une carte, le logo de Main sur toute la case (son dessin n'en couvre qu'environ les deux tiers).
struct ChimpDrawerBadge: View {
    let icon: ChimpDrawerIcon
    let width: CGFloat

    var body: some View {
        ChimpDrawerIconView(
            icon: icon,
            size: icon == .main || icon == .fees
                ? CGSize(width: width, height: width)
                : CGSize(width: width, height: (width / ChimpSize.cardAspectRatio).rounded()),
            cornerRadius: (width * 0.14).rounded()
        )
        .frame(width: width, height: width)
    }
}

/// Sélecteur de tiroir en haut d'un écran (« INTO Main account ▾ », D1 ; « FROM Main account $820 → $770 ▾ », C2) :
/// la carte du tiroir en grand, le libellé au-dessus du nom, le solde (« avant → après ») dessous, sur une seule ligne,
/// et un rond ▾. Sans action (un seul tiroir possible), le rond disparaît et la ligne n'est plus un bouton.
struct ChimpDrawerPicker: View {
    /// Libellé court en majuscules (« Into », « From »).
    let label: LocalizedStringKey
    let icon: ChimpDrawerIcon
    /// Nom du tiroir (« Main account », « Jungle's wallet »).
    let title: String
    /// Solde actuel, déjà formaté (C2). Masqué si `nil`.
    var balance: String?
    /// Solde après l'opération, déjà formaté, affiché après une flèche (« → 695 USDC »).
    var balanceAfter: String?
    var accessibilityHint: LocalizedStringKey = "Choose where the money lands"
    var action: (() -> Void)?

    var body: some View {
        if let action {
            Button(action: action) { row(showsChevron: true) }
                .buttonStyle(ChimpPressableStyle())
                .accessibilityHint(Text(accessibilityHint))
        } else {
            row(showsChevron: false)
        }
    }

    private func row(showsChevron: Bool) -> some View {
        HStack(spacing: ChimpSpacing.m) {
            ChimpDrawerBadge(icon: icon, width: ChimpSize.drawerPickerIcon)
            // Avec un solde, sa ligne est toujours là et n'en fait qu'une (réduite s'il le faut) : la hauteur ne change
            // jamais pendant la saisie du montant (retour du 2026-10-01 : la ligne passait de 1 à 3 lignes).
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .chimpFont(.label)
                    .textCase(.uppercase)
                    .foregroundStyle(.chimpTextSecondary)
                Text(verbatim: title)
                    .chimpFont(.optionTitle)
                    .foregroundStyle(.chimpTextPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                balanceText
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .black))
                    .foregroundStyle(.chimpTextPrimary)
                    .frame(width: ChimpSize.drawerPickerChevron, height: ChimpSize.drawerPickerChevron)
                    .cartoonSurface(Circle(), fill: Color(.chimpSurface), border: ChimpBorder.thin)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, ChimpSpacing.m + ChimpBorder.regular)
        .padding(.leading, ChimpSpacing.ml + ChimpBorder.regular)
        .padding(.trailing, ChimpSpacing.m + ChimpBorder.regular)
        .frame(minHeight: ChimpSize.minimumTouchTarget)
        .cartoonSurface(RoundedRectangle(cornerRadius: ChimpRadius.control), fill: Color(.chimpSurfaceSecondary))
        .contentShape(RoundedRectangle(cornerRadius: ChimpRadius.control))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var balanceText: some View {
        if let balance {
            HStack(spacing: ChimpSpacing.xxs) {
                Text(verbatim: balance)
                    .foregroundStyle(.chimpTextSecondary)
                    .chimpRollingNumber(balance)
                if let balanceAfter {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 11, weight: .black))
                        .foregroundStyle(.chimpTextSecondary)
                        .accessibilityLabel(Text("then"))
                    Text(verbatim: balanceAfter)
                        .fontWeight(.black)
                        .foregroundStyle(.chimpTextPrimary)
                        .chimpRollingNumber(balanceAfter)
                }
            }
            .chimpFont(.caption)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
    }
}

/// Ligne de choix d'un tiroir dans une feuille (C3 « Where should it come from? », D1) :
/// icône du tiroir, nom, sous-titre, bouton radio.
struct ChimpDrawerOptionRow: View {
    let icon: ChimpDrawerIcon
    let title: String
    /// Solde (C3) ou règle de dépense (D1), déjà formaté. Masqué si `nil`.
    var subtitle: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        ChimpOptionRow(title: title, subtitle: subtitle, isSelected: isSelected, action: action) {
            ChimpDrawerBadge(icon: icon, width: ChimpSize.drawerOptionIcon)
        }
    }
}

/// Ligne de choix dans une feuille (tiroir, actif…) : icône, titre, sous-titre, bouton radio.
/// La ligne choisie est jaune, avec une ombre.
struct ChimpOptionRow<Icon: View>: View {
    let title: String
    /// Ce que c'est, sous le titre (« Mexican government bonds, by Etherfuse », maquette E3p). Masqué si `nil`.
    var detail: String? = nil
    /// Sous-titre déjà formaté. Masqué si `nil`.
    var subtitle: String?
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let icon: Icon

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ChimpRadius.control)
        Button(action: action) {
            HStack(spacing: ChimpSpacing.m) {
                icon
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .chimpFont(.optionTitle)
                    if let detail {
                        Text(verbatim: detail)
                            .chimpFont(.captionS)
                            .fontWeight(.heavy)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .chimpFont(.captionS)
                            .foregroundStyle(isSelected ? Color(.chimpOnAccent) : Color(.chimpTextSecondary))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                radio
            }
            .foregroundStyle(isSelected ? Color(.chimpOnAccent) : Color(.chimpTextPrimary))
            .padding(.vertical, 13 + ChimpBorder.regular)
            .padding(.horizontal, ChimpSpacing.ml + ChimpBorder.regular)
        }
        .buttonStyle(ChimpSurfaceButtonStyle(
            shape: shape,
            fill: isSelected ? Color(.chimpAccent) : Color(.chimpSurface),
            shadow: isSelected ? .tile : ChimpShadow(x: 0, y: 0)
        ))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// Rond vide, ou rond plein avec un anneau intérieur jaune (maquette : `inset 0 0 0 4px #FFD11E`).
    private var radio: some View {
        Circle()
            .fill(isSelected ? Color(.chimpOutline) : .clear)
            .padding(isSelected ? ChimpBorder.regular + 4 : 0)
            .overlay { Circle().strokeBorder(Color(.chimpOutline), lineWidth: ChimpBorder.regular) }
            .frame(width: ChimpSize.radio, height: ChimpSize.radio)
            .accessibilityHidden(true)
    }
}

private struct ChimpDrawerPickerPreview: View {
    @State private var selection = "main"

    var body: some View {
        VStack(spacing: ChimpSpacing.listGap) {
            ChimpDrawerPicker(label: "Into", icon: .main, title: "Main account") {}
            ChimpDrawerPicker(label: "Into", icon: .card(.jungle), title: "Jungle's wallet")
                .padding(.bottom, ChimpSpacing.xl)
            ChimpDrawerOptionRow(icon: .main, title: "Main account", subtitle: "$820", isSelected: selection == "main") {
                selection = "main"
            }
            ChimpDrawerOptionRow(icon: .card(.jungle), title: "Jungle's wallet", subtitle: "$62.50", isSelected: selection == "jungle") {
                selection = "jungle"
            }
            ChimpDrawerOptionRow(icon: .card(.banana), title: "Banana's wallet", subtitle: "$102.50", isSelected: selection == "banana") {
                selection = "banana"
            }
        }
        .padding(ChimpSpacing.screenMargin)
        .frame(maxHeight: .infinity)
        .background(Color(.chimpBackground))
    }
}

#Preview("Light") {
    ChimpDrawerPickerPreview()
}

#Preview("Dark") {
    ChimpDrawerPickerPreview()
        .preferredColorScheme(.dark)
}
