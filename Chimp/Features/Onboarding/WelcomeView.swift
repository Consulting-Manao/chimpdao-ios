import SwiftUI

/// A1 · Welcome : premier écran de l'app tant qu'aucun compte n'est ouvert sur ce téléphone.
/// « I don't have a card yet » n'apparaît que là où un compte sans carte peut naître : la flotte du
/// réseau doit publier un code de compte qui gère les passkeys (§5.8). Ailleurs — le mainnet
/// aujourd'hui — le lien reste caché, plutôt que montré puis refusé. Masqué faute de destination
/// depuis le 2026-09-29, il en a une depuis le 2026-12-05.
struct WelcomeView: View {
    let onStart: () -> Void
    /// `nil` : pas de création sans carte sur ce réseau, le lien ne s'affiche pas.
    var onWithoutCard: (() -> Void)?
    /// Ce qui a été trouvé des cartes connues d'un autre réseau, `nil` pour l'accueil normal.
    var note: CrossNetworkNote?
    /// Roue dentée du catalogue et du mode admin (Debug et Testing) ; `nil` en Release.
    var onDeveloper: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: ChimpSpacing.sm) {
                Image(.tileLogo)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 36)
                    .accessibilityHidden(true)
                Text(verbatim: "ChimpDAO")
                    .chimpFont(.brand)
                    .foregroundStyle(.chimpOnHeaderPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let onDeveloper {
                    ChimpHeaderSettingsButton(action: onDeveloper)
                }
            }
            .padding(.top, ChimpSpacing.s + ChimpSpacing.headerTopBreathing)
            .padding(.horizontal, ChimpSpacing.fullScreenMargin)

            (Text("Your wallet") + Text(verbatim: "\n") + Text("is a card.").foregroundColor(Color(.chimpAccent)))
                .chimpFont(.welcomeTitle)
                .foregroundStyle(.chimpOnHeaderPrimary)
                .lineSpacing(0)
                .shadow(color: Color(.chimpOutline), radius: 0, x: 3, y: 3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, ChimpSpacing.xxxl)
                .padding(.horizontal, ChimpSpacing.fullScreenMargin)
                .accessibilityAddTraits(.isHeader)

            if let note {
                // Arrivée sur un réseau où ce téléphone connaît des cartes mais pas de compte : on dit
                // ce qui se passe, au lieu de laisser l'accueil générique donner l'impression qu'on
                // repart de zéro (retour de Barth du 2026-12-08).
                VStack(alignment: .leading, spacing: ChimpSpacing.xxs) {
                    Text(verbatim: note.title)
                        .chimpFont(.rowTitle)
                        .foregroundStyle(.chimpOnHeaderPrimary)
                    Text(verbatim: note.detail)
                        .chimpFont(.bodyM)
                        .foregroundStyle(.chimpOnHeaderSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(ChimpSpacing.m)
                .background {
                    RoundedRectangle(cornerRadius: ChimpRadius.panel)
                        .fill(Color(.chimpHeaderShade))
                }
                .padding(.top, ChimpSpacing.l)
                .padding(.horizontal, ChimpSpacing.fullScreenMargin)
            }

            VStack(spacing: ChimpSpacing.lg) {
                Spacer(minLength: ChimpSpacing.l)
                ChimpSpeechBubble(text: "Hi, I'm Chimpy! Ready to swing into your jungle?")
                Image(.chimpyWave)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 330)
                    .chimpBob(duration: 4.5)
                    .layoutPriority(-1)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 34)
            .padding(.bottom, ChimpSpacing.xxs)
            .frame(maxWidth: .infinity)

            VStack(spacing: ChimpSpacing.xs) {
                ChimpButton("Let's start", size: .large, action: onStart)
                if let onWithoutCard {
                    ChimpButton("I don't have a card yet", kind: .linkOnHeader, action: onWithoutCard)
                }
            }
                .padding(.top, ChimpSpacing.l)
                .padding(.horizontal, ChimpSpacing.fullScreenMargin)
                .padding(.bottom, ChimpSpacing.l)
        }
        .chimpFullScreenBackground()
    }
}

#Preview {
    WelcomeView(onStart: {}, onDeveloper: {})
}
