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
        /// Les cartes du compte (`cards()`) : chacune peut signer.
        let acceptedKeys: [ChipPublicKey]
        /// Les passkeys du compte que cette app peut faire signer.
        let passkeys: [PasskeySigner]

        var digest: Data { authorization.digest }
    }

    /// Avant la signature : `cards()` et `passkeys()` du compte, puis simulation de l'appel (ordre 2). Rien n'est signé
    /// ni envoyé.
    func preparePasskeyChange(account: String, change: PasskeyChange) async throws -> PreparedPasskeyChange {
        let source = try await client.account(config.feePayer)
        let accounts = ChimpAccountClient(client: client, config: config)
        let members = try await accounts.cards(account: account, source: try PocketClient.copy(source)).map(\.publicKey)
        let passkeys = try await accounts.passkeys(account: account, source: try PocketClient.copy(source))
        let authorization = try await AuthorizedCall.prepareAccountEntry(
            client: client, source: source, account: account, contract: account, function: change.function,
            arguments: try change.arguments(), passphrase: config.passphrase
        )
        return PreparedPasskeyChange(
            account: account, change: change, authorization: authorization, acceptedKeys: members,
            passkeys: PasskeyMainSigning.usable(passkeys)
        )
    }

    func needsRefresh(_ prepared: PreparedPasskeyChange) async throws -> Bool {
        SorobanAuth.needsRefresh(expirationLedger: prepared.authorization.expirationLedger, currentLedger: try await client.latestLedger())
    }

    /// Après la signature : `AccountAuth` dans l'entrée (carte : `recovery_id` cherché par simulation ; passkey :
    /// `Webauthn`), frais par le serveur de frais, envoi. Renvoie le hash. Un signataire que le compte ne liste pas est
    /// refusé sans rien envoyer.
    func submitPasskeyChange(_ prepared: PreparedPasskeyChange, signed: MainSignature, feeSigner: FeeSigner) async throws -> String {
        let source = try await client.account(config.feePayer)
        let arguments = try prepared.change.arguments()
        let transaction: Transaction
        switch signed {
        case .card(let signed):
            guard prepared.acceptedKeys.contains(signed.card.publicKey) else {
                throw ChipError.cardNotAccepted(tapped: signed.card.publicKey)
            }
            guard signed.signatures.count == 1, let signature = signed.signatures.first else {
                throw ChipError.malformedResponse("expected 1 signature, got \(signed.signatures.count)")
            }
            transaction = try await AuthorizedCall.assembled(
                client: client, source: source, contract: prepared.account, function: prepared.change.function,
                arguments: arguments, entry: prepared.authorization.entry, curve: signed.card.curve, signature: signature,
                rejectionCodes: RecoveryIDSearch.RejectionCode.account,
                envelope: { ChipAuthEncoding.accountAuth(publicKey: signed.card.publicKey, chipAuth: $0) }
            )
        case .passkey(let signed):
            guard prepared.passkeys.contains(where: { $0.publicKey == signed.key }) else {
                throw PasskeyError.invalid("that passkey isn't on this account")
            }
            transaction = try await AuthorizedCall.assembled(
                client: client, source: source, contract: prepared.account, function: prepared.change.function,
                arguments: arguments, entry: prepared.authorization.entry, passkey: signed
            )
        }
        return try await client.refitAndSubmit(transaction, feeSigner: feeSigner)
    }

    /// `passkeys()` du compte, la seule source de vérité.
    func passkeys(account: String) async throws -> [PasskeySigner] {
        try await ChimpAccountClient(client: client, config: config).passkeys(account: account, source: try await client.account(config.feePayer))
    }
}
