import Foundation
import stellarsdk

/// Lecture d'un contrat par simulation (`readContract` du terminal) : rien n'est signé ni
/// envoyé. Ce dont un adaptateur a besoin du réseau ; une implémentation scriptée sert aux tests.
protocol ContractReading {
    /// La valeur rendue par `function` ; une simulation sans valeur est une erreur (`readValue`), jamais « rien ».
    func readValue(contract: String, function: String, arguments: [SCValXDR]) async throws -> SCValXDR
}

/// Lecture par le RPC du réseau. Source des simulations : le payeur de frais avec une séquence quelconque (une
/// simulation ne lit ni ne consomme la séquence), donc aucun appel `getAccount` par lecture.
struct SimulationReader: ContractReading {
    let client: SorobanClient
    let source: String
    /// Lectures d'affichage (Grow, flotte) : gardées par `ReadCache` (60 s, vidée par chaque envoi et par « tirer pour
    /// rafraîchir »), une même lecture lancée par deux écrans n'en fait qu'une. `nil` : toujours relu (devis d'un swap,
    /// vérifications juste avant une signature).
    var cache: ReadCache? = nil

    func readValue(contract: String, function: String, arguments: [SCValXDR]) async throws -> SCValXDR {
        let read = { [client, source] in
            try await client.readValue(
                source: try Account(accountId: source, sequenceNumber: 0), contract: contract, function: function, arguments: arguments
            )
        }
        guard let cache else { return try await read() }
        let key = "sim:\(client.config.passphrase):\(contract):\(function):" + arguments.map { $0.xdrEncoded ?? "?" }.joined(separator: ",")
        return try await cache.read(key, read)
    }
}

/// Pourquoi un swap ne peut pas se faire, dit simplement (D2, « erreurs gérées »).
enum SwapError: Error, Equatable, LocalizedError {
    /// Aucune paire (ou aucun pool) entre ces actifs chez ce protocole.
    case noRoute
    /// Le pool n'a pas assez de liquidité pour ce montant.
    case insufficientLiquidity
    /// Le prix a bougé : le pool rend moins que le minimum signé (avant l'envoi, ou refus du contrat).
    case slippageExceeded
    /// L'échéance du swap est passée avant l'exécution.
    case deadlineExpired
    /// Le devis est invraisemblable (plus que la réserve du pool, ou plus qu'au prix spot) : refusé, jamais affiché.
    case implausibleQuote

    var errorDescription: String? {
        switch self {
        case .noRoute: "No route between these assets."
        case .insufficientLiquidity: "The pool doesn't have enough liquidity for this amount."
        case .slippageExceeded: "The price moved past the minimum you agreed to."
        case .deadlineExpired: "The swap's deadline passed."
        case .implausibleQuote: "The quote doesn't look right (more than the pool holds, or better than its own price)."
        }
    }
}
