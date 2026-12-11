import Foundation
import P256K
import stellarsdk
import Testing
@testable import ChimpDAO

/// Histoire, sur testnet : une app comme Stellar Lab prépare un transfert depuis un Main account, la carte le signe dans
/// Réglages › Sign a transaction, et l'app d'origine re-simule, fait signer les frais et l'envoie. Puis les refus : une
/// entrée V1, un appel du compte lui-même, un autre réseau.
///
/// La carte est la carte logicielle n° 1 du terminal (`tests/harness/fakeChipClient.ts` : clé secrète de 32 octets `01`),
/// enrôlée sur testnet et listée par le Main `mainAccount`. Seul le lecteur est simulé : la signature est vraie, et le
/// contrat la vérifie. Un transfert d'un stroop du Main au relayer.
@Suite(.serialized)
struct RawSigningStoryTests {
    private let config = ChimpNetworkConfig.testnet
    private let mainAccount = "CBQHZ7SXQN2DNS6XLK4CDXOBPFCJZ5GBGNRVKKDN7ITEPAJ6OOS2YQ3Q"
    private let softwareCard = try! P256K.Signing.PrivateKey(dataRepresentation: Data(repeating: 1, count: 32), format: .uncompressed)

    /// Ce que fait l'app d'origine : un transfert XLM du Main, simulé en « recording » (source = le relayer), assemblé.
    private func labTransfer(_ client: ChimpDAO.SorobanClient) async throws -> Transaction {
        let xlm = try SACClient.contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: client.network)
        let transaction = try client.contractCall(
            source: try await client.account(config.feePayer), contract: xlm, function: "transfer",
            arguments: try SACClient.transferArguments(from: mainAccount, to: config.feePayer, units: 1)
        )
        try client.assemble(transaction, with: try await client.simulate(transaction))
        return transaction
    }

    private func sep7(_ transaction: Transaction, passphrase: String) throws -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+/=&;")
        let xdr = try transaction.encodedEnvelope().addingPercentEncoding(withAllowedCharacters: allowed)!
        return "web+stellar:tx?xdr=\(xdr)&network_passphrase=\(passphrase.addingPercentEncoding(withAllowedCharacters: allowed)!)"
    }

    @Test func aCardSignsALabTransferThatTheLabThenSends() async throws {
        let client = ChimpDAO.SorobanClient(config: config)
        let service = RawSigningService(client: client, config: config)
        let request = try RawSigning.request(from: try sep7(try await labTransfer(client), passphrase: config.passphrase))

        let plan = try await service.prepare(request)
        let card = ChipKeyInfo(kind: .infineon2Go, publicKey: try ChipPublicKey(softwareCard.publicKey.dataRepresentation), pinActive: false)
        #expect(plan.account == mainAccount)
        #expect(plan.acceptedKeys.contains(card.publicKey))
        #expect(plan.stillNeeded.isEmpty)

        let signature = try softwareCard.signature(for: try HashDigest([UInt8](plan.digest))).compactRepresentation
        let handedBack = try plan.signedEnvelope(card: card, signature: .secp256k1(signature: signature))

        // L'app d'origine : re-simulation (`enforce`), frais, envoi.
        let hash = try await client.refitAndSubmit(try Transaction(envelopeXdr: handedBack), feeSigner: WorkerFeeSigner(url: config.feeSignerURL))
        #expect(hash.count == 64)
    }

    @Test func whatACardRefusesBeforeAnyTap() async throws {
        let client = ChimpDAO.SorobanClient(config: config)
        let service = RawSigningService(client: client, config: config)
        let transfer = try await labTransfer(client)
        let envelope = try RawSigning.request(xdr: try transfer.encodedEnvelope(), networkID: nil).envelope
        let target = try #require(RawSigning.unsigned(envelope.tx).first)
        guard case .addressV2(let credentials) = target.entry.credentials else {
            Issue.record("a simulation should return V2 credentials")
            return
        }

        func replacing(_ entry: SorobanAuthorizationEntryXDR) -> RawSigning.Request {
            var transaction = envelope.tx
            guard case .invokeHostFunctionOp(var invoke) = transaction.operations[0].body else { fatalError() }
            invoke.auth = [entry]
            transaction.operations[0].body = .invokeHostFunctionOp(invoke)
            return RawSigning.Request(envelope: TransactionV1EnvelopeXDR(tx: transaction, signatures: []), networkID: nil)
        }

        let v1 = SorobanAuthorizationEntryXDR(credentials: .address(credentials), rootInvocation: target.entry.rootInvocation)
        await #expect(throws: RawSigning.Refusal.unboundFormat) { try await service.prepare(replacing(v1)) }

        // Un appel du compte lui-même, sous l'appel racine : le transfert, puis `add_card` du Main.
        let addCard = try SorobanAuth.contractInvocation(contract: mainAccount, function: "add_card", arguments: [])
        var root = target.entry.rootInvocation
        root.subInvocations = [addCard]
        let selfCall = SorobanAuthorizationEntryXDR(credentials: .addressV2(credentials), rootInvocation: root)
        await #expect(throws: RawSigning.Refusal.changesControl(function: "add_card")) { try await service.prepare(replacing(selfCall)) }

        let mainnet = try RawSigning.request(from: try sep7(transfer, passphrase: Network.public.passphrase))
        await #expect(throws: RawSigning.Refusal.otherNetwork("Mainnet")) { try await service.prepare(mainnet) }
    }
}
