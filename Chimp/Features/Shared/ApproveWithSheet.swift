import SwiftUI

/// « Approve with » : le Main a des cartes et des passkeys, et l'une ou l'autre approuve ce qu'il fait. Ce sont des pairs
/// (CLIENT-INTEGRATION §5.11) : deux boutons du même poids, aucun mis en avant. La même feuille pour l'envoi, le swap,
/// Grow, la carte perdue, les passkeys et les mises à jour ; l'ajout d'une carte pose les deux boutons sur son écran.
struct ApproveWithSheet: View {
    /// Ce qui est approuvé, dit une fois de plus (règle 8).
    let what: LocalizedStringKey
    let onPasskey: () -> Void
    let onCard: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: ChimpSpacing.sm) {
            Text("Approve with")
                .chimpFont(.displayS)
                .foregroundStyle(.chimpTextPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(what)
                .chimpFont(.bodyS)
                .foregroundStyle(.chimpTextSecondary)
            ChimpButton("A passkey", kind: .secondary, action: onPasskey)
                .padding(.top, ChimpSpacing.sm)
            ChimpButton("A card", kind: .secondary, action: onCard)
            ChimpButton("Cancel", kind: .link, action: onCancel)
        }
        .padding(.horizontal, ChimpSpacing.xxl)
        .padding(.vertical, ChimpSpacing.l)
    }
}
