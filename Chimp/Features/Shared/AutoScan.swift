import Foundation

/// Le scan démarre tout seul après le PIN (ou après la vérification pour une carte sans PIN), sans « Scan my card »
/// (demande de Barth du 2026-11-04). La feuille « approchez la carte » reste derrière la fenêtre NFC d'iOS : son bouton
/// sert à retaper après une annulation ou un échec, jamais relancé tout seul.
enum AutoScan {
    /// Court délai : le temps de voir le dernier point du PIN se remplir avant la fenêtre NFC d'iOS.
    static let pause: Duration = .milliseconds(300)

    /// Lance `scan` après la pause, si `isStillWanted` le confirme encore à ce moment-là (feuille toujours ouverte, aucun
    /// scan démarré entre-temps par « Scan my card »).
    static func start(when isStillWanted: @escaping () -> Bool, scan: @escaping () async -> Void) {
        Task {
            try? await Task.sleep(for: pause)
            guard isStillWanted() else { return }
            await scan()
        }
    }
}

/// Les attentes d'un parcours qui signe (Envoyer, Swap, Vault). Les tests les passent à zéro (`immediate`).
struct FlowTiming {
    /// Entre le PIN et la fenêtre NFC.
    var scanPause: Duration = AutoScan.pause
    /// Après l'expiration annoncée d'une autorisation, avant de revérifier : l'heure n'est qu'une estimation du ledger.
    var expiryMargin: Duration = .seconds(1)
    /// Après la dernière touche, avant de demander un devis (le RPC public est lent).
    var quoteDebounce: Duration = .milliseconds(400)

    static let immediate = FlowTiming(scanPause: .zero, expiryMargin: .zero, quoteDebounce: .zero)
}
