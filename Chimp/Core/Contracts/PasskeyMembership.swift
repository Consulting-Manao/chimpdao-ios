import Foundation
import stellarsdk

/// Ajouter ou retirer une passkey du Main, signé par une **carte** du compte (CLIENT-INTEGRATION §5.10). Portage
/// d'`addPasskey` et `removePasskey` (`chain/provisioning.ts`), même découpage que `add_card` : simuler, puis signer
/// (ordre 2), n'importe quelle carte du compte peut signer.
///
/// Laissé de côté : la signature par une passkey. L'app sait l'encoder (`ChipAuthEncoding.passkeyAccountAuth`) mais ne
/// l'utilise encore nulle part ; un Main sans carte ne peut donc pas encore gérer ses passkeys depuis l'iPhone.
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
        /// Les cartes du compte (`cards()`) : chacune peut signer.
        let acceptedKeys: [ChipPublicKey]

        var digest: Data { authorization.digest }
    }

    /// Avant le tap : `cards()` du compte, puis simulation de l'appel (ordre 2). Rien n'est signé ni envoyé.
    func preparePasskeyChange(account: String, change: PasskeyChange) async throws -> PreparedPasskeyChange {
        let source = try await client.account(config.feePayer)
        let members = try await ChimpAccountClient(client: client, config: config)
            .cards(account: account, source: try PocketClient.copy(source)).map(\.publicKey)
        let authorization = try await AuthorizedCall.prepareAccountEntry(
            client: client, source: source, account: account, contract: account, function: change.function,
            arguments: try change.arguments(), passphrase: config.passphrase
        )
        return PreparedPasskeyChange(account: account, change: change, authorization: authorization, acceptedKeys: members)
    }

    func needsRefresh(_ prepared: PreparedPasskeyChange) async throws -> Bool {
        SorobanAuth.needsRefresh(expirationLedger: prepared.authorization.expirationLedger, currentLedger: try await client.latestLedger())
    }

    /// Après le tap : `AccountAuth { auth, key: carte }` dans l'entrée, simulation (`recovery_id`), frais par le serveur
    /// de frais, envoi. Renvoie le hash. Une carte hors du compte est refusée sans rien envoyer.
    func submitPasskeyChange(_ prepared: PreparedPasskeyChange, signed: CardSignatures, feeSigner: FeeSigner) async throws -> String {
        guard prepared.acceptedKeys.contains(signed.card.publicKey) else {
            throw ChipError.cardNotAccepted(tapped: signed.card.publicKey)
        }
        guard signed.signatures.count == 1, let signature = signed.signatures.first else {
            throw ChipError.malformedResponse("expected 1 signature, got \(signed.signatures.count)")
        }
        let transaction = try await AuthorizedCall.assembled(
            client: client, source: try await client.account(config.feePayer),
            contract: prepared.account, function: prepared.change.function, arguments: try prepared.change.arguments(),
            entry: prepared.authorization.entry, curve: signed.card.curve, signature: signature,
            rejectionCodes: RecoveryIDSearch.RejectionCode.account,
            envelope: { ChipAuthEncoding.accountAuth(publicKey: signed.card.publicKey, chipAuth: $0) }
        )
        return try await client.refitAndSubmit(transaction, feeSigner: feeSigner)
    }

    /// `passkeys()` du compte, la seule source de vérité.
    func passkeys(account: String) async throws -> [PasskeySigner] {
        try await ChimpAccountClient(client: client, config: config).passkeys(account: account, source: try await client.account(config.feePayer))
    }
}
