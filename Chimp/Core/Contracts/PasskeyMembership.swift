import Foundation
import stellarsdk

/// Ajouter ou retirer une passkey du Main (CLIENT-INTEGRATION §5.10). Portage d'`addPasskey` et `removePasskey`
/// (`chain/provisioning.ts`), même découpage que `add_card` : simuler, puis signer (ordre 2). N'importe quel signataire
/// du compte peut signer, une carte ou une passkey, y compris celle qu'on retire.
extension CardMembershipClient {
    enum PasskeyChange: Equatable, Sendable {
        case add(PasskeySigner)
        /// Le point SEC1 de 65 octets de la passkey retirée.
        case remove(publicKey: Data)

        var function: String {
            switch self {
            case .add: "add_passkey"
            case .remove: "remove_passkey"
            }
        }

        func arguments() throws -> [SCValXDR] {
            switch self {
            case .add(let signer): [try ChipAuthEncoding.passkeySigner(signer)]
            case .remove(let key): [.bytes(key)]
            }
        }
    }

    struct PreparedPasskeyChange {
        let account: String
        let change: PasskeyChange
        let authorization: AuthorizedCall.AccountEntry
        /// Cartes et passkeys du compte : chacun peut approuver.
        let approvers: Approvers

        var digest: Data { authorization.digest }
    }

    /// Avant l'approbation : cartes et passkeys du compte, puis simulation de l'appel (ordre 2). Rien n'est signé ni
    /// envoyé.
    func preparePasskeyChange(account: String, change: PasskeyChange) async throws -> PreparedPasskeyChange {
        let source = try await client.account(config.feePayer)
        async let approvers = accounts.approvers(account: account, source: source)
        let authorization = try await AuthorizedCall.prepareAccountEntry(
            client: client, source: source, account: account, contract: account, function: change.function,
            arguments: try change.arguments(), passphrase: config.passphrase
        )
        return PreparedPasskeyChange(account: account, change: change, authorization: authorization, approvers: try await approvers)
    }

    func needsRefresh(_ prepared: PreparedPasskeyChange) async throws -> Bool {
        SorobanAuth.needsRefresh(expirationLedger: prepared.authorization.expirationLedger, currentLedger: try await client.latestLedger())
    }

    /// Après l'approbation : elle va dans l'entrée (`AuthorizedCall.assembled`), frais par le serveur de frais, envoi.
    /// Renvoie le hash.
    func submitPasskeyChange(_ prepared: PreparedPasskeyChange, signed: Approval, feeSigner: FeeSigner) async throws -> String {
        let transaction = try await AuthorizedCall.assembled(
            client: client, source: try await client.account(config.feePayer), contract: prepared.account,
            function: prepared.change.function, arguments: try prepared.change.arguments(),
            entry: prepared.authorization.entry, approval: signed, approvers: prepared.approvers
        )
        return try await client.refitAndSubmit(transaction, feeSigner: feeSigner)
    }

    /// `passkeys()` du compte, la seule source de vérité.
    func passkeys(account: String) async throws -> [PasskeySigner] {
        try await accounts.passkeys(account: account, source: try await client.account(config.feePayer))
    }
}
