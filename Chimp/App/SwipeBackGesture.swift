import SwiftUI
import UIKit

/// Les écrans poussés cachent la barre de navigation d'iOS (leur en-tête est `ChimpHeader`).
/// iOS désactive alors le glissement depuis le bord gauche pour revenir en arrière : posé sur la racine d'une pile, ce
/// contrôleur invisible le réactive pour elle, dès qu'il y a un écran sous l'écran affiché, sauf quand un écran
/// l'interdit (`blocksSwipeBack`).
private struct SwipeBack: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            navigationController?.interactivePopGestureRecognizer?.delegate = self
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (navigationController?.viewControllers.count ?? 0) > 1 && !SwipeBackLock.isLocked
        }
    }
}

/// Interdit le retour par glissement, pour toute l'app, tant qu'un écran le demande
/// (ex. : pendant la signature et l'envoi d'une transaction).
enum SwipeBackLock {
    static var isLocked = false
}

extension View {
    /// La racine d'une pile dont les écrans cachent la barre de navigation : le retour par glissement y reste possible.
    func swipesBack() -> some View {
        background(SwipeBack())
    }

    /// Interdit le retour par glissement depuis le bord tant que `isBlocked` est vrai.
    /// Le verrou est levé quand l'écran disparaît, pour ne jamais rester bloqué.
    func blocksSwipeBack(_ isBlocked: Bool) -> some View {
        onChange(of: isBlocked, initial: true) { _, blocked in
            SwipeBackLock.isLocked = blocked
        }
        .onDisappear {
            SwipeBackLock.isLocked = false
        }
    }
}
