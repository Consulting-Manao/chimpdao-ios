import Foundation

/// Pages web publiques de l'app, sur chimpdao.xyz (sources dans le dépôt chimpdao-landing). **Seul endroit** où leurs
/// adresses sont écrites (CLAUDE.md, « Config/ »). Les mêmes pour tous les réseaux ; la barre finale évite une redirection.
///
/// Aide et contact passent par le site (décision de Pamphile du 2026-12-11) : `/support` répond aux questions et donne
/// l'adresse de contact.
enum PublicPages {
    /// Conditions d'utilisation de l'app.
    static let terms = URL(string: "https://chimpdao.xyz/terms/")!
    /// Politique de confidentialité. Aussi demandée par App Store Connect.
    static let privacy = URL(string: "https://chimpdao.xyz/privacy/")!
    /// Aide (FAQ) et contact.
    static let support = URL(string: "https://chimpdao.xyz/support/")!
}
