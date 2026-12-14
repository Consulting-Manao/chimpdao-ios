import Foundation

/// Le réseau choisi dans Réglages › Network, dans toutes les apps (décision du 2026-12-14 : un seul build, le réseau
/// se choisit dans l'app). Sans choix, c'est le réseau de la compilation (`CHIMP_TESTNET`).
///
/// Le choix tient dans `UserDefaults` et ne porte que le nom du réseau. Chaque réseau a déjà ses
/// propres fichiers (`FileLocalWalletStore(network:)`, l'activité, les soldes), donc basculer ne
/// mélange jamais deux réseaux : on retrouve le compte du réseau qu'on rejoint, s'il y en a un.
enum ChimpNetworkChoice {
    static let defaultsKey = "chimp.developer.network"

    /// Le réseau demandé, ou `nil` : celui du build.
    static var current: StellarNetwork? {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(StellarNetwork.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: defaultsKey) }
    }
}
