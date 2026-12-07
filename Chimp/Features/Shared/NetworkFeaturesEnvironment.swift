import SwiftUI

extension EnvironmentValues {
    /// Les fonctions du réseau de la session (`ChimpNetworkConfig.features`), posées une fois au lancement
    /// (`ChimpApp`). Par défaut, aucune : un écran hors de l'app (aperçu) ne montre jamais une fonction éteinte.
    @Entry var chimpFeatures: NetworkFeatures = .none
    /// Le réseau de la session, pour les textes qui ne parlent du testnet que sur le testnet. `nil` hors de l'app.
    @Entry var chimpNetwork: StellarNetwork? = nil
    /// Changer de réseau depuis les réglages, **builds de développement seulement** : `ChimpApp` pose la
    /// vraie action, qui reconstruit la session sur l'autre réseau. Ailleurs, elle ne fait rien.
    @Entry var chimpSwitchNetwork: (StellarNetwork) -> Void = { _ in }
}
