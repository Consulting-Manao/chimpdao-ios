import Foundation
import stellarsdk

/// Un appel de contrat autorisé par une carte ou une passkey, découpé pour l'iPhone en **avant le tap** (réseau, règle 9)
/// et **après le tap** (signature posée, simulation, `recovery_id`). Brique commune au paiement (`PaymentClient`), aux
/// intégrations, aux mises à jour du code et aux cérémonies des cartes et des passkeys.
///
/// Un seul ordre pour tout autorisateur, Main account ou wallet d'une carte, `Manual` ou `Managed` : « signer puis
/// simuler » (`preSignedAuthEntry` du terminal). L'arbre déclaré par l'app devient l'entrée, la carte ou la passkey la
/// signe, et seule la transaction qui la porte est simulée (`enforce`). Rien de ce qui est signé ne vient d'une
/// simulation : un serveur RPC ne peut rien y glisser (règle 8). Et un contrat dont le code suit la flotte (CAP-85), que
/// la simulation « recording » ne sait pas émuler (`Error(Auth, InvalidAction)`, CLIENT-INTEGRATION §7), se signe comme
/// les autres. Contrepartie : un arbre déclaré faux n'échoue qu'à la simulation qui suit le tap ; les arbres des
/// adaptateurs sont tenus contre des entrées enregistrées sur testnet (`RecordedAuthTreeTests`).
enum AuthorizedCall {
    /// Avant le tap : l'entrée de `invocation` pour `authorizer`, expiration = dernier ledger + 120, nonce aléatoire.
    static func declare(
        _ invocation: SorobanAuthorizedInvocationXDR, authorizer: String, client: SorobanClient, passphrase: String
    ) async throws -> DeclaredAuthorization {
        try DeclaredAuthorization(
            authorizer: authorizer, invocation: invocation, passphrase: passphrase,
            expirationLedger: try await client.latestLedger() + SorobanAuth.expirationLedgers, nonce: try SorobanAuth.randomNonce()
        )
    }

    /// Après l'approbation : sa signature va dans l'entrée (`Approval.signature`, refusée si elle ne vient pas de
    /// `approvers`), une transaction neuve (source = payeur de frais) porte l'entrée signée, elle est simulée (`enforce`,
    /// `prepareTransaction` du terminal) et assemblée. Carte secp256k1 : `recovery_id` cherché par simulation (refus
    /// `#201` Pocket, `#301` compte). Rien n'est envoyé : suivre avec `refitAndSubmit`.
    static func assembled(
        client: SorobanClient,
        source: Account,
        contract: String,
        function: String,
        arguments: [SCValXDR],
        entry: SorobanAuthorizationEntryXDR,
        approval: Approval,
        approvers: Approvers,
        pocket: Bool = false
    ) async throws -> Transaction {
        let build = { (recoveryID: UInt32) async throws -> Transaction in
            let signature = try approval.signature(approvers: approvers, pocket: pocket, recoveryID: recoveryID)
            let transaction = try client.contractCall(
                source: try PocketClient.copy(source), contract: contract, function: function,
                arguments: arguments, auth: [try SorobanAuth.restamped(entry, signature: signature)]
            )
            try client.assemble(transaction, with: try await client.simulate(transaction))
            return transaction
        }
        guard approval.needsRecoveryID else { return try await build(0) }
        let codes = pocket ? RecoveryIDSearch.RejectionCode.pocket : RecoveryIDSearch.RejectionCode.account
        return try await RecoveryIDSearch.first(rejectionCodes: codes, attempt: build).result
    }
}
