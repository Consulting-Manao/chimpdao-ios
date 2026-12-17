import Foundation

/// Tout ce que l'app garde sur ce téléphone : les fichiers de **chaque** réseau (compte, historique, soldes, dans
/// `Application Support/ChimpDAO`), les préférences (`UserDefaults` : réglages, réseau choisi, historique de Grow, dernier
/// ledger vu, réglages de développement) et l'horloge des ledgers en mémoire. « Erase everything on this phone » efface
/// tout (décision de Barth du 2026-10-19) : la session n'efface que les fichiers de son réseau, d'où le dossier entier ici.
enum PhoneData {
    static func eraseAll(defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier, files: URL? = nil) throws {
        let folder = try files ?? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appending(path: "ChimpDAO", directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        if let domain { defaults.removePersistentDomain(forName: domain) }
        LedgerClock.forgetShared()
        FeeKeyVault.shared.eraseAll()
        FeeAccounts.unlockFailed = []
    }
}
