import CryptoKit
import Foundation
import stellarsdk

/// Stellar Asset Contract : la version « contrat » d'un actif (XLM, USDC). Portage de `sacForAsset`
/// et de `sacBalance` (`chain/stellar.ts`).
struct SACClient {
    let client: SorobanClient

    /// Tous les SAC ont 7 décimales on-chain (`SAC_DECIMALS`).
    static let decimals = 7

    /// Adresse du SAC d'un actif : `Asset(code, émetteur).contractId(passphrase)` (XLM : `Asset.native()`).
    static func contractID(for asset: Asset, network: Network) throws -> String {
        let preimage = HashIDPreimageXDR.contractID(HashIDPreimageContractIDXDR(
            networkID: HashXDR(network.networkId),
            contractIDPreimage: .fromAsset(try asset.toXDR())
        ))
        return try Data(SHA256.hash(data: Data(try XDREncoder.encode(preimage)))).encodeContractId()
    }

    /// Actifs Stellar de l'app, XLM puis USDC (`assetsOf(network, "stellar")` du terminal), avec l'adresse de leur SAC ;
    /// puis les stablebonds d'Etherfuse du réseau (CETES), **par l'adresse exacte de `Config/`**
    /// (elle-même vérifiée contre `code:émetteur`, `IntegrationConfig.problems`). C'est la liste blanche de l'app : un
    /// jeton n'est reconnu (soldes, Activity, swap) que par l'adresse de son contrat, jamais par son code.
    static func stellarAssets(config: ChimpNetworkConfig) throws -> [(code: String, contract: String)] {
        let network = Network.custom(passphrase: config.passphrase)
        let usdc = Asset(type: AssetType.ASSET_TYPE_CREDIT_ALPHANUM4, code: "USDC", issuer: try KeyPair(accountId: config.usdcIssuer))!
        let stablebonds = config.etherfuse?.stablebonds.map { ($0.code, $0.contract) } ?? []
        let usdy = config.ondo.map { [($0.usdy.code, $0.usdy.contract)] } ?? []
        // Jetons SEP-41 de Solv (pas des SAC, 8 décimales) : même `balance` et mêmes événements `transfer`.
        let solv = config.solv.map { [($0.solvBTC.code, $0.solvBTC.contract), ($0.xSolvBTC.code, $0.xSolvBTC.contract)] } ?? []
        return [
            ("XLM", try contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: network)),
            ("USDC", try contractID(for: usdc, network: network)),
        ] + stablebonds + usdy + solv
    }

    /// `balance(holder)` en unités on-chain (entier, 7 décimales). `nil` si la simulation n'a rendu aucune valeur :
    /// solde inconnu, sur lequel on ne dépense jamais. Les pannes réseau remontent.
    func balance(token: String, holder: String, source: Account) async throws -> Decimal? {
        let holderAddress = holder.hasPrefix("C") ? try SCAddressXDR(contractId: holder) : try SCAddressXDR(accountId: holder)
        guard let value = try await client.read(source: source, contract: token, function: "balance", arguments: [.address(holderAddress)]) else {
            return nil
        }
        guard let parts = value.i128 else { throw StellarError.invalidResponse("balance returned \(value)") }
        return Self.decimal(parts)
    }

    /// Les soldes de `holder` dans plusieurs jetons, en unités on-chain, avec un seul `getLedgerEntries` : l'entrée
    /// `Balance(holder)` de chaque jeton, `{amount, authorized, clawback}` pour un SAC (relevée sur mainnet le
    /// 2026-12-15), et l'instance de chaque jeton, qui dit s'il est un SAC. Le RPC rend aussi une entrée archivée (il
    /// n'omet que celles qui n'existent pas, `ledgerentries.go` de stellar-rpc) : pour un SAC, pas d'entrée veut dire
    /// zéro. Un jeton qui n'est pas un SAC, ou un compte G (son solde est dans le compte ou sa trustline, pas dans le
    /// SAC), est lu par `balance`, en simulation.
    func balances(tokens: [String], holder: String, source: Account) async throws -> [Decimal?] {
        let holderAddress = try Self.address(holder)
        let isContract = holder.hasPrefix("C")
        let balanceKeys = try tokens.map { token in
            try Self.encoded(.contractData(LedgerKeyContractDataXDR(
                contract: try SCAddressXDR(contractId: token), key: .vec([.symbol("Balance"), .address(holderAddress)]), durability: .persistent
            )))
        }
        let instanceKeys = try tokens.map { try Self.encoded(try FleetClient.instanceKey($0)) }
        var entries: [String: LedgerEntryDataXDR] = [:]
        for entry in try await client.ledgerEntries(balanceKeys + instanceKeys) { entries[entry.key] = entry.valueXdr }
        return try await withThrowingTaskGroup(of: (Int, Decimal?).self) { group in
            for (index, token) in tokens.enumerated() {
                guard isContract, let instance = entries[instanceKeys[index]], FleetClient.executable(from: instance) == .asset else {
                    group.addTask { (index, try await balance(token: token, holder: holder, source: source)) }
                    continue
                }
                guard case .contractData(let data)? = entries[balanceKeys[index]] else {
                    group.addTask { (index, 0) }
                    continue
                }
                guard let amount = data.val.map?.first(where: { $0.key.symbol == "amount" })?.val.i128 else {
                    throw StellarError.invalidResponse("balance entry of \(token) is malformed")
                }
                group.addTask { (index, Self.decimal(amount)) }
            }
            var result = [Decimal?](repeating: nil, count: tokens.count)
            for try await (index, units) in group { result[index] = units }
            return result
        }
    }

    private static func encoded(_ key: LedgerKeyXDR) throws -> String {
        guard let encoded = key.xdrEncoded else { throw StellarError.invalidResponse("could not encode ledger key") }
        return encoded
    }

    /// `transfer(from, to, amount)` d'un SAC (`new Contract(token).call("transfer", from, to, i128)` du terminal).
    /// `amount` en unités on-chain (stroops pour XLM), entier positif.
    static func transferOperation(token: String, from: String, to: String, units: UInt64) throws -> InvokeHostFunctionOperation {
        try InvokeHostFunctionOperation.forInvokingContract(
            contractId: token,
            functionName: "transfer",
            functionArguments: try transferArguments(from: from, to: to, units: units)
        )
    }

    /// Arguments de `transfer` (`transferArgs` de `payFromChipAccount`) : `Address.fromString(…).toScVal()` pour `from`
    /// et `to` (G, M ou C), puis le montant en `i128`.
    static func transferArguments(from: String, to: String, units: UInt64) throws -> [SCValXDR] {
        [.address(try address(from)), .address(try address(to)), .i128(Int128PartsXDR(hi: 0, lo: units))]
    }

    /// `Address.fromString` : contrat (C), compte (G) ou compte multiplexé (M, memo ID plié dedans, que le SDK
    /// encode en `SC_ADDRESS_TYPE_MUXED_ACCOUNT`).
    static func address(_ strkey: String) throws -> SCAddressXDR {
        strkey.hasPrefix("C") ? try SCAddressXDR(contractId: strkey) : try SCAddressXDR(accountId: strkey)
    }

    // MARK: Paiement

    /// Avant le tap : l'entrée `transfer` que `from` (Main account ou wallet d'une carte) autorise (`preSignedAuthEntry`).
    /// Le SAC est le contrat appelé, `from` l'autorisateur, sans sous-appel : « a SAC transfer is the one node it
    /// authorizes ». Expiration = ledger actuel + 120, nonce aléatoire. Le `digest` est ce que la puce signera.
    static func declareTransfer(
        token: String,
        from: String,
        to: String,
        units: UInt64,
        passphrase: String,
        currentLedger: UInt32,
        nonce: Int64
    ) throws -> DeclaredAuthorization {
        try DeclaredAuthorization(
            authorizer: from,
            invocation: try SorobanAuth.contractInvocation(
                contract: token, function: "transfer", arguments: try transferArguments(from: from, to: to, units: units)
            ),
            passphrase: passphrase,
            expirationLedger: currentLedger + SorobanAuth.expirationLedgers,
            nonce: nonce
        )
    }

    // MARK: Montants

    enum AmountError: Error, Equatable, LocalizedError {
        /// Montant nul ou négatif (`amount must be positive`).
        case notPositive
        /// Plus de décimales que l'actif n'en permet : on refuse au lieu de tronquer, pour que le montant signé
        /// soit exactement celui affiché.
        case tooManyDecimals(allowed: Int)
        /// Au-delà de ce qu'un entier de 64 bits peut porter (~1,8 milliard d'unités de l'actif).
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .notPositive: "The amount must be positive."
            case .tooManyDecimals(let allowed): "The amount has more than \(allowed) decimals."
            case .tooLarge: "The amount is too large."
            }
        }
    }

    /// Montant de l'actif → unités on-chain (`toUnits(amount, keypadDecimals, chainDecimals)` de `lib/amount.ts`).
    /// Calcul exact en base 10 (`Decimal`), jamais par un `Double`, indépendant de la langue du téléphone.
    /// Écart volontaire : `toUnits` tronque les décimales en trop ; ici elles sont refusées.
    /// `chainDecimals` : 7 pour un SAC ; un jeton SEP-41 peut en avoir d'autres (8 pour SolvBTC et xSolvBTC, 2026-11-05).
    static func units(of amount: Decimal, keypadDecimals: Int, chainDecimals: Int = decimals) throws(AmountError) -> UInt64 {
        guard amount > 0 else { throw .notPositive }
        let keypadScaled = amount * pow(Decimal(10), keypadDecimals)
        guard isWhole(keypadScaled) else { throw .tooManyDecimals(allowed: keypadDecimals) }
        let scaled = amount * pow(Decimal(10), chainDecimals)
        guard isWhole(scaled), scaled <= Decimal(UInt64.max) else { throw .tooLarge }
        // `Decimal` → texte (toujours avec « . » et sans séparateur) → entier : aucune perte possible.
        guard let units = UInt64(NSDecimalNumber(decimal: scaled).stringValue) else { throw .tooLarge }
        return units
    }

    private static func isWhole(_ value: Decimal) -> Bool {
        var input = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &input, 0, .down)
        return rounded == value
    }

    /// `i128` → entier décimal exact (`hi · 2⁶⁴ + lo`), sans passer par un `Double`.
    static func decimal(_ parts: Int128PartsXDR) -> Decimal {
        Decimal(parts.hi) * Decimal(string: "18446744073709551616")! + Decimal(parts.lo)
    }

    /// Unités on-chain → montant de l'actif (division exacte par 10⁷, ou par 10^`chainDecimals` pour un jeton qui en a
    /// d'autres).
    static func amount(fromUnits units: Decimal, chainDecimals: Int = decimals) -> Decimal {
        units / pow(Decimal(10), chainDecimals)
    }
}
