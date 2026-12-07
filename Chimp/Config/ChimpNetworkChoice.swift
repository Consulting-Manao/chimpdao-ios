import Foundation

/// Le réseau choisi à la main, **dans les builds de développement seulement**.
///
/// En Release, le réseau est décidé à la compilation (`CHIMP_TESTNET`) et rien ne peut le changer :
/// une app publiée ne doit pas pouvoir basculer sur le mainnet par un réglage, ni l'inverse. C'est
/// aussi ce que dit déjà la ligne des réglages, qui ne propose d'options que dans un build de
/// développement (décision de Barth du 2026-09-30).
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

    /// Les builds qui ont le catalogue et le mode admin : Debug et Testing. Jamais la Release.
    static var isAllowed: Bool {
        #if DESIGN_CATALOG
        true
        #else
        false
        #endif
    }
}
