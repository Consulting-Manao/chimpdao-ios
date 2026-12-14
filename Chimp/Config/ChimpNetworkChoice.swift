import Foundation

/// Le réseau choisi à la main dans les réglages, dans les builds compilés avec `CHIMP_NETWORK_SWITCH` : Chimp Dev,
/// Chimp Admin et Chimp Test (l'app de TestFlight, mainnet par défaut, décision du 2026-12-14). Ailleurs (l'app de
/// l'App Store), le réseau est celui de la compilation et rien ne peut le changer.
///
/// Le choix tient dans `UserDefaults` et ne porte que le nom du réseau. Chaque réseau a déjà ses
/// propres fichiers (`FileLocalWalletStore(network:)`, l'activité, les soldes), donc basculer ne
/// mélange jamais deux réseaux : on retrouve le compte du réseau qu'on rejoint, s'il y en a un.
enum ChimpNetworkChoice {
    static let defaultsKey = "chimp.developer.network"

    /// Le réseau demandé, ou `nil` : celui du build.
    static var current: StellarNetwork? {
        get {
            guard isAllowed else { return nil }
            return UserDefaults.standard.string(forKey: defaultsKey).flatMap(StellarNetwork.init(rawValue:))
        }
        set {
            guard isAllowed else { return }
            UserDefaults.standard.set(newValue?.rawValue, forKey: defaultsKey)
        }
    }

    static var isAllowed: Bool {
        #if CHIMP_NETWORK_SWITCH
        true
        #else
        false
        #endif
    }
}
