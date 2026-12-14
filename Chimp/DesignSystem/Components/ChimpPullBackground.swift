import SwiftUI

extension View {
    /// Fond révélé au-dessus de l'en-tête d'un défilement quand on tire pour rafraîchir : la couleur de l'en-tête et son
    /// motif. À poser sur le `ScrollView`, avant `.ignoresSafeArea(edges: .top)`. Derrière le défilement, donc sous la roue
    /// de chargement. Wallet (retour de Barth, 2026-10-02), Grow (même rendu, 2026-11-05) et le détail d'un tiroir.
    func chimpPullBackground(_ color: Color, patternOpacity: Double = ChimpOpacity.pattern) -> some View {
        modifier(PullBackground(color: color, patternOpacity: patternOpacity))
    }
}

/// Distance tirée, dans un objet à part : seule la bande la lit, l'écran n'est pas recalculé pendant le geste.
@Observable
private final class Pull {
    var distance: CGFloat = 0
}

private struct PullBackground: ViewModifier {
    let color: Color
    let patternOpacity: Double
    @State private var pull = Pull()

    func body(content: Content) -> some View {
        content
            // Le décalage brut, pas le cadre de l'en-tête : pendant le rafraîchissement, ce cadre ne compte pas la place
            // de la roue et la bande s'arrêtait 60 pt au-dessus de l'en-tête (liseré sombre, 2026-12-11).
            .onScrollGeometryChange(for: CGFloat.self) { max(0, -$0.contentOffset.y) } action: { pull.distance = $1 }
            .background(alignment: .top) {
                PullBand(pull: pull, color: color, patternOpacity: patternOpacity)
            }
    }
}

private struct PullBand: View {
    let pull: Pull
    let color: Color
    let patternOpacity: Double

    var body: some View {
        // Seulement la bande découverte au-dessus de l'en-tête (rien au repos) : sous un en-tête plus court que le Wallet,
        // un fond de hauteur fixe dépassait derrière les pastilles de Grow (retour de Barth, 2026-11-06). 2 pt de plus,
        // cachés sous l'en-tête, évitent un liseré. Le motif est décalé de la distance tirée pour continuer exactement
        // celui de l'en-tête.
        let height = pull.distance + 2
        let tile = ChimpPattern.tileHeight
        color
            .overlay(alignment: .top) {
                ChimpPattern(opacity: patternOpacity)
                    .frame(height: height + tile)
                    .offset(y: pull.distance.truncatingRemainder(dividingBy: tile) - tile)
            }
            .frame(height: height)
            .clipped()
    }
}
