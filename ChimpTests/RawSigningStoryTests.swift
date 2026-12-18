import Foundation
import P256K
import stellarsdk
import Testing
@testable import ChimpDAO

/// Histoire, sur testnet : une app comme Stellar Lab prépare un transfert depuis un Main account, la carte le signe dans
/// Réglages › Sign a transaction (l'écran, `RawSigningModel`), et l'app d'origine re-simule, fait signer les frais et
/// l'envoie. Puis les refus : une entrée V1, un appel du compte lui-même, un autre réseau.
///
/// La carte est la carte logicielle n° 1 du terminal (`tests/harness/fakeChipClient.ts` : clé secrète de 32 octets `01`),
/// enrôlée sur testnet et listée par le Main `mainAccount`. Seul le lecteur est simulé : la signature est vraie, et le
/// contrat la vérifie. Un transfert d'un stroop du Main à `legacyDeployer` (un compte G qui existe).
@Suite(.serialized)
struct RawSigningStoryTests {
    private let config = ChimpNetworkConfig.testnet
    private let mainAccount = "CBQHZ7SXQN2DNS6XLK4CDXOBPFCJZ5GBGNRVKKDN7ITEPAJ6OOS2YQ3Q"
    private let softwareCard = try! P256K.Signing.PrivateKey(dataRepresentation: Data(repeating: 1, count: 32), format: .uncompressed)

    /// Ce que fait l'app d'origine : un transfert XLM du Main, payé par `source`, simulé en « recording », assemblé.
    private func labTransfer(_ client: ChimpDAO.SorobanClient, source: Account) async throws -> Transaction {
        let xlm = try SACClient.contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: client.network)
        let transaction = try client.contractCall(
            source: source, contract: xlm, function: "transfer",
            arguments: try SACClient.transferArguments(from: mainAccount, to: config.legacyDeployer, units: 1)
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

    /// L'écran, de bout en bout : la transaction collée, la revue qui montre l'appel tel qu'il sera signé, une carte d'un
    /// autre compte refusée sans PIN, la bonne carte lue puis son PIN, le second tap, et la transaction rendue que l'app
    /// d'origine envoie.
    @MainActor @Test(.timeLimit(.minutes(3))) func aCardSignsALabTransferThatTheLabThenSends() async throws {
        let client = ChimpDAO.SorobanClient(config: config)
        let reader = SoftwareReader(card: try P256K.Signing.PrivateKey(dataRepresentation: Data(repeating: 0x42, count: 32), format: .uncompressed))
        let model = RawSigningModel(service: RawSigningService(client: client, config: config), signer: reader, knownAccounts: [])

        let lab = try await TestnetFees.account()
        let transfer = try await labTransfer(client, source: try await client.source(paidBy: lab))
        // Du XDR collé ne nomme pas son réseau : la revue dit pour lequel la carte signe, et qu'il n'était pas nommé.
        model.text = try transfer.encodedEnvelope()
        await model.read()
        #expect(model.stage == .review && model.network == .testnet && !model.namesItsNetwork)
        model.startOver()
        model.text = try sep7(transfer, passphrase: config.passphrase)
        await model.read()
        #expect(model.stage == .review && model.namesItsNetwork)
        let plan = try #require(model.plan)
        #expect(plan.account == mainAccount)
        #expect(plan.stillNeeded.isEmpty)
        let shown = try #require(RawSigningView.calls(plan.entry.rootInvocation).first)
        #expect(shown.call == "transfer(\(mainAccount), \(config.legacyDeployer), 1)")
        #expect(shown.contract == (try SACClient.contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: client.network)))

        model.approve()
        await model.scanCard()
        #expect(model.tapIssue == .notOnThisAccount)
        #expect(reader.pinsReceived == 0)

        reader.card = softwareCard
        await model.scanCard()
        #expect(model.stage == .signing(.pin))
        model.pinEntered("1234")
        await model.scanCard()
        guard case .signed(let handedBack) = model.stage else {
            Issue.record("not signed: \(String(describing: model.tapIssue)) \(model.technicalDetails ?? "")")
            return
        }
        #expect(reader.pinsReceived == 1)

        // L'app d'origine : re-simulation (`enforce`), frais, envoi.
        let hash = try await client.refitAndSubmit(try Transaction(envelopeXdr: handedBack), fee: lab)
        #expect(hash.count == 64)
    }

    /// Garde de la revue : un argument texte ou un nom de fonction qui contient un saut de ligne et une adresse reste sur
    /// sa propre ligne, échappé ; il ne peut pas imiter la ligne du contrat.
    @Test func aCallCannotFakeALineOfTheReview() throws {
        let fake = "x\n\(mainAccount)"
        let node = try SorobanAuth.contractInvocation(contract: mainAccount, function: fake, arguments: [.string(fake)])
        let shown = try #require(RawSigningView.calls(node).first)
        #expect(!shown.call.contains("\n"))
        #expect(shown.contract == mainAccount)
    }

    @Test func whatACardRefusesBeforeAnyTap() async throws {
        let client = ChimpDAO.SorobanClient(config: config)
        let service = RawSigningService(client: client, config: config)
        // Rien n'est envoyé : la source n'a pas besoin d'exister.
        let transfer = try await labTransfer(client, source: try config.readAccount())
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

    /// Revue de sécurité F-18ec65587f : la préparation est refaite au tap, et ses réponses viennent du RPC. La carte ne
    /// signe que ce que la revue a montré : refaite pour la même transaction, seule l'expiration change ; un autre appel,
    /// une autre entrée, un autre compte ou d'autres cartes sont refusés.
    @Test func aCardSignsOnlyWhatWasReviewed() async throws {
        let client = ChimpDAO.SorobanClient(config: config)
        let service = RawSigningService(client: client, config: config)
        let request = { (transaction: Transaction) in try RawSigning.request(xdr: try transaction.encodedEnvelope(), networkID: nil) }
        let transfer = try await labTransfer(client, source: try config.readAccount())
        let reviewed = try await service.prepare(try request(transfer))
        #expect(try await service.prepare(try request(transfer)).matches(reviewed))

        let xlm = try SACClient.contractID(for: Asset(type: AssetType.ASSET_TYPE_NATIVE)!, network: client.network)
        let more = try client.contractCall(
            source: try config.readAccount(), contract: xlm, function: "transfer",
            arguments: try SACClient.transferArguments(from: mainAccount, to: config.legacyDeployer, units: 2)
        )
        try client.assemble(more, with: try await client.simulate(more))
        #expect(!(try await service.prepare(try request(more))).matches(reviewed))

        func changing(operation: Int? = nil, index: Int? = nil, address: String? = nil, keys: [ChipPublicKey]? = nil) -> RawSigning.Plan {
            let target = RawSigning.Unsigned(
                operation: operation ?? reviewed.target.operation, index: index ?? reviewed.target.index, entry: reviewed.target.entry,
                address: address ?? reviewed.account
            )
            return RawSigning.Plan(
                envelope: reviewed.envelope, target: target, entry: reviewed.entry, digest: reviewed.digest,
                expirationLedger: reviewed.expirationLedger, acceptedKeys: keys ?? reviewed.acceptedKeys, stillNeeded: reviewed.stillNeeded
            )
        }
        #expect(changing().matches(reviewed))
        #expect(!changing(operation: reviewed.target.operation + 1).matches(reviewed))
        #expect(!changing(index: reviewed.target.index + 1).matches(reviewed))
        #expect(!changing(address: config.legacyDeployer).matches(reviewed))
        #expect(!changing(keys: []).matches(reviewed))
    }

    /// La même garde, à l'écran : entre la revue et le tap, le RPC ajoute une carte à la liste du compte. La carte posée ne
    /// signe rien, et l'écran revient à la saisie en disant pourquoi.
    @MainActor @Test func aCardSignsNothingOnceTheRPCChangesItsAnswer() async throws {
        let transfer = try await labTransfer(ChimpDAO.SorobanClient(config: config), source: try config.readAccount())
        let cards = Locked([try ChipPublicKey(softwareCard.publicKey.dataRepresentation)])
        // Le plus haut ledger que l'horloge partagée accepte : plus bas, il deviendrait le repère des histoires de testnet.
        let latest = try #require(LedgerClock.shared(for: config).maximumLedger(margin: 0))
        let client = ScriptedRPC.client(config) { method, _ in
            guard method == "simulateTransaction" else { return ["id": "", "protocolVersion": 23, "sequence": latest] }
            let listed = SCValXDR.vec(cards.withLock { $0 }.flatMap { CardMembershipClient.addCardArguments(publicKey: $0, curve: .secp256k1) })
            return ["latestLedger": latest, "results": [["auth": [String](), "xdr": listed.xdrEncoded ?? ""]]]
        }
        let signer = RecordingSigner()
        let model = RawSigningModel(service: RawSigningService(client: client, config: config), signer: signer, knownAccounts: [])
        model.text = try transfer.encodedEnvelope()
        await model.read()
        #expect(model.stage == .review)

        cards.withLock { $0.append(Fixture.infineonKey) }
        model.approve()
        await model.scanCard()
        #expect(signer.calls.isEmpty && model.stage == .input)
        #expect(model.refusal == RawSigning.Refusal.changedSinceReview.errorDescription)
    }
}

/// Le lecteur, avec la carte qui y est posée (une carte avec PIN) : lue au premier tap, elle signe au second avec son PIN.
/// Comme la vraie, une carte que le compte n'accepte pas ne reçoit ni PIN ni signature.
private final class SoftwareReader: ChipSigner {
    var card: P256K.Signing.PrivateKey
    private(set) var pinsReceived = 0

    init(card: P256K.Signing.PrivateKey) { self.card = card }

    private func tapped(_ acceptedKeys: [ChipPublicKey]) throws -> ChipKeyInfo {
        let info = ChipKeyInfo(kind: .infineon2Go, publicKey: try ChipPublicKey(card.publicKey.dataRepresentation), pinActive: true)
        guard acceptedKeys.contains(info.publicKey) else { throw ChipError.cardNotAccepted(tapped: info.publicKey) }
        return info
    }

    func readOrSign(digests: [Data], acceptedKeys: [ChipPublicKey]) async throws -> ReadOrSign {
        .needsPIN(try tapped(acceptedKeys))
    }

    func sign(digests: [Data], acceptedKeys: [ChipPublicKey], pin: String?) async throws -> CardSignatures {
        let info = try tapped(acceptedKeys)
        guard pin != nil else { throw ChipError.pinRequired }
        pinsReceived += 1
        let signatures = try digests.map { digest in
            ChipSignedDigest.secp256k1(signature: try card.signature(for: HashDigest([UInt8](digest))).compactRepresentation)
        }
        return CardSignatures(card: info, signatures: signatures)
    }

    func sign(digests: [Data], expectedKey: ChipPublicKey, pin: String?) async throws -> [ChipSignedDigest] {
        try await sign(digests: digests, acceptedKeys: [expectedKey], pin: pin).signatures
    }

    func setPINAndSign(digests: [Data], expectedKey: ChipPublicKey, newPIN: String) async throws -> PINSetupSignatures {
        throw ChipError.pinUnsupported
    }

    func verifyPIN(expectedKey: ChipPublicKey, pin: String) async throws {}
}
