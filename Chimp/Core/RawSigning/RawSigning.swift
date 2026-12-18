import CryptoKit
import Foundation
import stellarsdk

/// Réglages › Sign a transaction : une transaction venue d'ailleurs (Stellar Lab, Stratum…) signée par une carte, puis
/// **rendue** (texte ou QR), jamais envoyée par l'app. Ni frais ni payeur de frais : c'est l'app d'origine qui la
/// re-simule, la signe comme source et l'envoie.
///
/// Ce qu'une carte signe ici est **l'autorisation d'un Main account**, une entrée Soroban de la transaction, jamais
/// une enveloppe classique (une carte ne signe pas en Ed25519) ni un hash nu (une signature non liée à un appel servirait
/// pour n'importe quel appel, AUTH.md). Ce qui est signé est lu ici, dans le XDR reçu ; le réseau ne dit que quelles cartes
/// le compte accepte.
///
/// Refus, avant toute carte :
/// - une entrée **V1** : son préimage ne nomme pas l'adresse, et la même carte signe aussi sa Pocket ; une signature
///   pourrait servir aux deux pour un appel qui ne nomme ni l'un ni l'autre (AUTH.md, « Digest / replay matrix »).
///   Une simulation ne rend des entrées V2 que si la requête porte `useUpgradedAuth: true` (le SDK Swift le met par
///   défaut, la CLI `stellar` non : elle rend du V1, relevé sur testnet et mainnet le 2026-12-14) ;
/// - un appel du compte lui-même, à n'importe quel niveau de l'arbre (cartes, passkeys, code, politique de mise à jour) :
///   ces gestes ont leurs propres écrans, une signature brute peut déplacer de l'argent, pas changer qui contrôle le compte ;
/// - un déploiement de contrat ; une entrée « avec délégués » ; plus d'un Main à signer ; un autre réseau.
///
/// Hors de la version 1 : les Pockets (aucune simulation n'en produit l'entrée, CLIENT-INTEGRATION §7, et la Pocket
/// n'a pas de lecture de sa carte) et les Main qui suivent la flotte (même raison).
enum RawSigning {
    enum Refusal: Error, Equatable, LocalizedError {
        case notATransaction
        case feeBump
        case otherNetwork(String)
        case nothingToSign
        case severalAccounts
        case noCardOnAccount
        case unboundFormat
        case delegates
        case changesControl(function: String)
        case deploysContract
        case changedSinceReview

        var errorDescription: String? {
            switch self {
            case .notATransaction: String(localized: "This isn't a Stellar transaction.")
            case .feeBump: String(localized: "This is a fee bump. Paste the transaction inside it.")
            case .otherNetwork(let name): String(localized: "This transaction is for \(name). ChimpDAO is on another network here.")
            case .nothingToSign: String(localized: "Nothing in this transaction asks a Chimp account for a signature.")
            case .severalAccounts: String(localized: "This transaction asks more than one Chimp account to sign. Sign them one at a time.")
            case .noCardOnAccount: String(localized: "This account has no card that can sign.")
            case .unboundFormat: String(localized: "This uses an older format that a card could sign twice. Ask the app for a newer one.")
            case .delegates: String(localized: "This asks for a delegated signature. ChimpDAO doesn't sign those yet.")
            case .changesControl(let function): String(localized: "This calls \(function) on the account itself. Cards and updates have their own screens.")
            case .deploysContract: String(localized: "This deploys a contract. ChimpDAO doesn't sign that here.")
            case .changedSinceReview: String(localized: "What your card would sign changed after you reviewed it, so nothing was signed. Paste the transaction again.")
            }
        }
    }

    /// Ce qu'on a lu : l'enveloppe, et le réseau qu'elle annonce (`nil` : du XDR collé, qui n'en dit rien).
    struct Request {
        let envelope: TransactionV1EnvelopeXDR
        /// `sha256` de la passphrase du réseau.
        let networkID: Data?
    }

    static func networkID(_ passphrase: String) -> Data { Data(SHA256.hash(data: Data(passphrase.utf8))) }

    /// Du XDR en base64, ou un lien SEP-7 `web+stellar:tx` (sans `network_passphrase`, c'est le réseau public).
    static func request(from text: String) throws(Refusal) -> Request {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("web+stellar:tx") else { return try request(xdr: trimmed, networkID: nil) }
        let items = URLComponents(string: trimmed)?.queryItems ?? []
        guard let xdr = items.first(where: { $0.name == "xdr" })?.value else { throw .notATransaction }
        let passphrase = items.first { $0.name == "network_passphrase" }?.value ?? Network.public.passphrase
        return try request(xdr: xdr, networkID: networkID(passphrase))
    }

    static func request(xdr: String, networkID: Data?) throws(Refusal) -> Request {
        switch try? TransactionEnvelopeXDR(fromBase64: xdr) {
        case .v1(let envelope)?: return Request(envelope: envelope, networkID: networkID)
        case .feeBump?: throw .feeBump
        case .v0?, nil: throw .notATransaction
        }
    }

    /// Le nom d'un réseau connu, pour le refus.
    static func networkName(_ id: Data) -> String {
        switch id {
        case networkID(Network.public.passphrase): "Mainnet"
        case networkID(Network.testnet.passphrase): "Testnet"
        default: String(localized: "another network")
        }
    }

    /// Une entrée d'adresse encore sans signature : où elle est dans la transaction, et qui doit la signer.
    struct Unsigned {
        let operation: Int
        let index: Int
        let entry: SorobanAuthorizationEntryXDR
        let address: String
    }

    static func unsigned(_ transaction: TransactionXDR) -> [Unsigned] {
        transaction.operations.enumerated().flatMap { operation, op -> [Unsigned] in
            guard case .invokeHostFunctionOp(let invoke) = op.body else { return [] }
            return invoke.auth.enumerated().compactMap { index, entry in
                let credentials: SorobanAddressCredentialsXDR
                switch entry.credentials {
                case .address(let found), .addressV2(let found): credentials = found
                case .addressWithDelegates(let found): credentials = found.addressCredentials
                case .sourceAccount: return nil
                }
                guard case .void = credentials.signature, let address = try? credentials.address.toStrKey() else { return nil }
                return Unsigned(operation: operation, index: index, entry: entry, address: address)
            }
        }
    }

    /// Les refus qui ne dépendent que de l'entrée : la variante, puis chaque nœud de l'arbre.
    static func check(_ entry: SorobanAuthorizationEntryXDR, account: String) throws(Refusal) {
        switch entry.credentials {
        case .addressV2: break
        case .address: throw .unboundFormat
        case .addressWithDelegates: throw .delegates
        case .sourceAccount: throw .nothingToSign
        }
        try check(entry.rootInvocation, account: account)
    }

    private static func check(_ node: SorobanAuthorizedInvocationXDR, account: String) throws(Refusal) {
        guard case .contractFn(let call) = node.function else { throw .deploysContract }
        if (try? call.contractAddress.toStrKey()) == account { throw .changesControl(function: call.functionName) }
        for sub in node.subInvocations { try check(sub, account: account) }
    }

    /// Prêt pour la carte : l'entrée avec son expiration, le digest que la carte signe, et ce qui manque encore ensuite.
    struct Plan {
        let envelope: TransactionV1EnvelopeXDR
        let target: Unsigned
        let entry: SorobanAuthorizationEntryXDR
        let digest: Data
        let expirationLedger: UInt32
        /// Les cartes que le compte accepte, vérifiées avant tout PIN.
        let acceptedKeys: [ChipPublicKey]
        /// Les autres adresses dont la signature manque encore (la source de la transaction signe toujours après).
        let stillNeeded: [String]

        var account: String { target.address }
        var source: String { envelope.tx.sourceAccount.accountId }

        /// La même signature que la revue, à l'expiration près : la même entrée de la même opération, le même compte, le
        /// même arbre d'appels et les mêmes cartes (revue de sécurité F-18ec65587f).
        func matches(_ reviewed: Plan) -> Bool {
            guard let tree = try? XDREncoder.encode(entry.rootInvocation), let shown = try? XDREncoder.encode(reviewed.entry.rootInvocation) else {
                return false
            }
            return tree == shown && target.operation == reviewed.target.operation && target.index == reviewed.target.index
                && account == reviewed.account && acceptedKeys == reviewed.acceptedKeys
        }

        /// L'enveloppe avec l'entrée signée (`AccountAuth { auth, key }`), en base64. Les signatures de l'enveloppe sont
        /// retirées : elles portaient sur l'ancien hash. Infineon : `recovery_id` trouvé sur le téléphone.
        func signedEnvelope(card: ChipKeyInfo, signature: ChipSignedDigest) throws -> String {
            guard acceptedKeys.contains(card.publicKey) else { throw ChipError.cardNotAccepted(tapped: card.publicKey) }
            let chipAuth: SCValXDR = switch (card.curve, signature) {
            case (.secp256k1, .secp256k1(let bytes)):
                try ChipAuthEncoding.chipAuthSecp256k1(
                    signature: bytes, recoveryID: try RecoveryID.of(signature: bytes, digest: digest, publicKey: card.publicKey)
                )
            case (.p256, .p256(let bytes, let rndB)):
                try ChipAuthEncoding.chipAuthSecp256r1(signature: bytes, rndB: rndB)
            default:
                throw ChipError.malformedResponse("the signature doesn't match the card's curve")
            }
            let signed = try SorobanAuth.restamped(entry, signature: ChipAuthEncoding.accountAuth(publicKey: card.publicKey, chipAuth: chipAuth))
            var transaction = envelope.tx
            guard case .invokeHostFunctionOp(var invoke) = transaction.operations[target.operation].body else {
                throw StellarError.invalidResponse("the signed entry is not in a contract call")
            }
            invoke.auth[target.index] = signed
            transaction.operations[target.operation].body = .invokeHostFunctionOp(invoke)
            let encoded = try XDREncoder.encode(TransactionEnvelopeXDR.v1(TransactionV1EnvelopeXDR(tx: transaction, signatures: [])))
            return Data(encoded).base64EncodedString()
        }
    }
}

/// La partie réseau : le réseau annoncé, quel contrat est un Main account (sa liste de cartes), le ledger de l'expiration.
struct RawSigningService {
    let client: SorobanClient
    let config: ChimpNetworkConfig

    func prepare(_ request: RawSigning.Request) async throws -> RawSigning.Plan {
        if let id = request.networkID, id != RawSigning.networkID(config.passphrase) {
            throw RawSigning.Refusal.otherNetwork(RawSigning.networkName(id))
        }
        let source = try config.readAccount()
        let accounts = ChimpAccountClient(client: client, config: config)
        let unsigned = RawSigning.unsigned(request.envelope.tx)
        var targets: [(RawSigning.Unsigned, [ChipPublicKey])] = []
        var others: [String] = []
        for address in Set(unsigned.map(\.address)).sorted() {
            // `cards()` qui « trappe » : ce contrat n'est pas un Main account. Une panne réseau, elle, remonte.
            guard address.hasPrefix("C"), let cards = try await Self.cards(of: address, accounts: accounts, source: source) else {
                others.append(address)
                continue
            }
            for entry in unsigned where entry.address == address { targets.append((entry, cards)) }
        }
        guard let (target, keys) = targets.first else { throw RawSigning.Refusal.nothingToSign }
        guard targets.count == 1 else { throw RawSigning.Refusal.severalAccounts }
        try RawSigning.check(target.entry, account: target.address)
        guard !keys.isEmpty else { throw RawSigning.Refusal.noCardOnAccount }

        let expiration = try await client.latestLedger() + SorobanAuth.expirationLedgers
        let entry = try SorobanAuth.restamped(target.entry, expirationLedger: expiration)
        return RawSigning.Plan(
            envelope: request.envelope, target: target, entry: entry,
            digest: try SorobanAuth.payloadHash(entry, passphrase: config.passphrase, expirationLedger: expiration),
            expirationLedger: expiration, acceptedKeys: keys, stillNeeded: others
        )
    }

    private static func cards(of address: String, accounts: ChimpAccountClient, source: Account) async throws -> [ChipPublicKey]? {
        do {
            return try await accounts.cards(account: address, source: source).map(\.publicKey)
        } catch StellarError.simulationFailed {
            return nil
        }
    }
}
