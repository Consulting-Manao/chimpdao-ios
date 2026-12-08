import SwiftUI

/// Clé de texte construite à l'exécution : Xcode ne l'extrait pas vers le String Catalog.
///
/// Pour les composants du design system qui attendent une `LocalizedStringKey` alors que le texte,
/// lui, vient du code : le message d'une erreur déjà mise en mots, une adresse, un nom saisi.
/// Le texte passé est rendu tel quel.
///
/// Vit ici, dans le design system, et **pas** dans le mode admin : les écrans qui affichent un refus
/// (passkeys, erreurs de carte) en ont besoin en Release aussi.
func untranslated(_ text: String) -> LocalizedStringKey {
    LocalizedStringKey(text)
}
