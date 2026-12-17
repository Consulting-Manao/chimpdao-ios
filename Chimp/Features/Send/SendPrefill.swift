import Foundation

/// Envoi prérempli : « Pay again » (reçu d'un envoi), « Send back » (reçu d'un paiement reçu) ou code QR scanné (C1).
///
/// Ce ne sont que des valeurs de départ : C1, C2 et C4 restent obligatoires, rien n'est signé sans la vérification
/// (décision de Barth du 2026-10-01 : adresse, actif **et** montant préremplis, C4 toujours).
struct SendPrefill: Hashable {
    /// Adresse G, M ou C, telle qu'elle sera vérifiée par `StellarAddressParser`.
    var address: String
    /// Memo ID d'une adresse G (lien SEP-7 avec `memo_type=MEMO_ID`).
    var memoID: UInt64?
    var asset: SendAsset?
    /// Montant exact dans l'actif ; ignoré s'il a plus de décimales que le pavé n'en permet (jamais arrondi).
    var amount: Decimal?
    /// Renvoi d'un paiement reçu à son expéditeur : Chimpy prévient qu'un exchange peut ne pas le reconnaître.
    var isSendBack = false
}
