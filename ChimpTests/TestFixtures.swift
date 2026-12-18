import Foundation
import Synchronization
import Testing
@testable import ChimpDAO

/// Ce que les histoires partagent : les adresses de testnet qu'elles citent, la carte Infineon simulée, un wallet figé,
/// et l'attente d'un état.
enum Fixture {
    /// Le Main de testnet des histoires (celui du wallet de démonstration).
    static let account = "CCDO6J7WOGPTKZA73FWECCIJ75TTOMHMCWLEGPYWIFCNSINM63UJDDYB"
    /// Un autre compte (Leo), pour les histoires à plusieurs comptes.
    static let otherAccount = "CDU45A6K2WTMLRDUEQ7SXGOUICJVRWSLZCYPLWB7W6FVQLD7LPNRVVFR"
    /// Les SAC de testnet : XLM (`Asset.native().contractId`) et l'USDC de Circle.
    static let xlmSAC = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
    static let usdcSAC = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"
    /// Les clés des deux cartes simulées : une Infineon (secp256k1, avec PIN) et une DUOX (P-256, sans PIN).
    static let infineonKey = MockChipReader.secp256k1Key
    static let duoxKey = MockChipReader.p256Key
}

/// Attend que `condition` soit vraie, en la relisant toutes les 5 ms. Au-delà de `timeout`, l'histoire échoue ici, en
/// le disant, plutôt qu'à l'assertion suivante. Le délai ne coûte qu'en cas d'échec : il est large.
func eventually(
    _ comment: Comment? = nil, timeout: Duration = .seconds(5), sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record(comment ?? "condition never met", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Un wallet figé : toujours le même instantané.
struct FixedWallet: WalletDataSource {
    var snapshot = WalletSnapshot(currency: .usd, main: DrawerBalance(assets: []), cards: [], weeklyChange: nil, usdPrices: [:], fetchedAt: .now)
    var firstName: String?
    func fetchWallet() async throws -> WalletSnapshot { snapshot }
}

/// Une Infineon simulée qui garde l'état d'une vraie : ses clés par emplacement, son PIN (`nil` : carte sans PIN), son
/// PUK et ses essais, et la vérification du PIN, remise à zéro par chaque SELECT. Elle refuse SIGN tant que le PIN
/// n'est pas vérifié. Toutes les commandes reçues sont gardées dans `sent`.
final class FakeInfineon: APDUTransport {
    /// Le code de déblocage que la carte rend quand un PIN est posé ou changé.
    static let issuedPUK = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
    /// La signature (DER) que rend SIGN.
    static let signature = Data(hex: "3044022011111111111111111111111111111111111111111111111111111111111111110220" + String(repeating: "22", count: 32))!

    /// Où la radio coupe (`ChipError.transport`).
    enum Drop: Equatable {
        case keyInfo, changePIN, generateKey
        /// UNLOCK PIN perdu : appliqué par la carte ou non.
        case unlock(applied: Bool)
        /// Après ce nombre de signatures réussies.
        case sign(after: Int)
        /// À partir de cette commande, quelle qu'elle soit.
        case command(Int)
    }

    private(set) var sent: [Data] = []
    private(set) var keys: [UInt8: ChipPublicKey] = [:]
    private(set) var pin: String?
    private(set) var pinBlocked: Bool
    private(set) var unlockFrames = 0
    private(set) var generateCount = 0
    private var puk: Data
    private var pukTries: Int
    private var verified = false
    private var signs = 0
    let drop: Drop?
    /// GENERATE KEY : la clé créée, son emplacement et le statut rendu ; GET KEY INFO d'un emplacement vide.
    var newKey: ChipPublicKey?
    var generatedSlot: UInt8 = 1
    var generateStatus: UInt16 = 0x9000
    var emptySlotStatus: UInt16 = 0x6A88

    var pinActive: Bool { pin != nil }

    init(key: ChipPublicKey?, pin: String? = "1234", pinBlocked: Bool = false, puk: Data = issuedPUK, pukTries: Int = 3, drop: Drop? = nil) {
        if let key { keys[1] = key }
        self.pin = pin
        self.pinBlocked = pinBlocked
        self.puk = puk
        self.pukTries = pukTries
        self.drop = drop
    }

    /// GET KEY INFO : 4 octets de compteur global, 4 de compteur de la clé, la clé, puis 2 octets que le lecteur ignore.
    static func keyInfo(_ key: ChipPublicKey) -> Data {
        Data([0, 0, 0, 7, 0, 0, 0, 3]) + key.bytes + [0xAA, 0xBB]
    }

    func send(_ apdu: Data) async throws -> APDUResponse {
        sent.append(apdu)
        if case .command(let n) = drop, sent.count >= n { throw ChipError.transport("Tag connection lost") }
        let bytes = [UInt8](apdu)
        let body = { apdu.subdata(in: 5..<(5 + Int(bytes[4]))) }
        if apdu == Infineon2Go.selectAPDU {
            verified = false
            return Self.status(0x9000, Data([pinActive ? 0x01 : 0x00, 0x01]))
        }
        switch (bytes[0], bytes[1]) {
        case (0x00, 0x02):
            if drop == .generateKey { throw ChipError.transport("Tag connection lost") }
            guard generateStatus == 0x9000, let newKey else { return Self.status(generateStatus) }
            generateCount += 1
            keys[generatedSlot] = newKey
            return Self.status(0x9000, Data([generatedSlot]))
        case (0x00, 0x16):
            if drop == .keyInfo { throw ChipError.transport("Tag connection lost") }
            guard let key = keys[bytes[2]] else { return Self.status(emptySlotStatus) }
            return Self.status(0x9000, Self.keyInfo(key))
        case (0x00, 0x40):
            guard pin == nil else { return Self.status(0x6985) }
            pin = String(decoding: body(), as: UTF8.self)
            puk = Self.issuedPUK
            return Self.status(0x9000, puk)
        case (0x00, 0x42):
            if drop == .changePIN { throw ChipError.transport("Tag connection lost") }
            let data = body()
            let currentLength = Int(data[data.startIndex])
            let current = String(decoding: data.dropFirst().prefix(currentLength), as: UTF8.self)
            guard pinActive, current == pin else { return Self.status(0x63C2) }
            let rest = data.dropFirst(1 + currentLength)
            pin = String(decoding: rest.dropFirst().prefix(Int(rest[rest.startIndex])), as: UTF8.self)
            puk = Self.issuedPUK
            return Self.status(0x9000, puk)
        case (0x00, 0x44):
            if pinBlocked { return Self.status(0x6983) }
            guard pinActive, String(decoding: body(), as: UTF8.self) == pin else { return Self.status(0x63C2) }
            verified = true
            return Self.status(0x9000)
        case (0x00, 0x18):
            if case .sign(let after) = drop, signs >= after { throw ChipError.transport("Tag connection lost") }
            guard !pinActive || verified else { return Self.status(0x6985) }
            signs += 1
            return Self.status(0x9000, Data(count: 8) + Self.signature)
        case (0x00, 0x46):
            unlockFrames += 1
            guard pukTries > 0 else { return Self.status(0x6983) }
            guard body().prefix(8) == puk else {
                pukTries -= 1
                return Self.status(0x63C0 | UInt16(pukTries))
            }
            if drop != .unlock(applied: false) {
                pin = nil
                pinBlocked = false
            }
            if case .unlock = drop { throw ChipError.transport("Tag connection lost") }
            return Self.status(0x9000)
        default:
            return Self.status(0x6D00)
        }
    }

    static func status(_ sw: UInt16, _ data: Data = Data()) -> APDUResponse {
        APDUResponse(data: data, sw1: UInt8(sw >> 8), sw2: UInt8(sw & 0xFF))
    }
}

/// Le vrai chemin de signature (`ChipSigning`) sur une carte simulée : les APDU envoyés sont ceux de l'app.
struct TransportSigner: ChipSigner {
    let card: FakeInfineon

    func sign(digests: [Data], expectedKey: ChipPublicKey, pin: String?) async throws -> [ChipSignedDigest] {
        try await ChipSigning.sign(card, digests: digests, expectedKey: expectedKey, pin: pin)
    }

    func sign(digests: [Data], acceptedKeys: [ChipPublicKey], pin: String?) async throws -> CardSignatures {
        try await ChipSigning.sign(card, digests: digests, acceptedKeys: acceptedKeys, pin: pin)
    }

    func readOrSign(digests: [Data], acceptedKeys: [ChipPublicKey]) async throws -> ReadOrSign {
        try await ChipSigning.readOrSign(card, digests: digests, acceptedKeys: acceptedKeys)
    }

    func setPINAndSign(digests: [Data], expectedKey: ChipPublicKey, newPIN: String) async throws -> PINSetupSignatures {
        try await ChipSigning.setPINAndSign(card, digests: digests, expectedKey: expectedKey, newPIN: newPIN)
    }

    func verifyPIN(expectedKey: ChipPublicKey, pin: String) async throws {
        try await ChipSigning.verifyPIN(card, expectedKey: expectedKey, pin: pin)
    }
}

/// Un nœud Stellar écrit par l'histoire, derrière le vrai client : il répond ce qu'un vrai pourrait répondre, mensonge
/// compris. `answer` reçoit la méthode et ses paramètres, et rend son `result`.
nonisolated final class ScriptedRPC: URLProtocol {
    typealias Answer = @MainActor (_ method: String, _ params: [String: Any]) -> [String: Any]
    @MainActor private static var answers: [String: Answer] = [:]

    @MainActor static func client(_ config: ChimpNetworkConfig = .testnet, answer: @escaping Answer) -> SorobanClient {
        let story = UUID().uuidString
        answers[story] = answer
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedRPC.self]
        configuration.httpAdditionalHeaders = ["Story": story]
        return SorobanClient(config: config, session: URLSession(configuration: configuration))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil),
              let reply = DispatchQueue.main.sync(execute: { [request] in MainActor.assumeIsolated { Self.reply(to: request) } }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply)
        client?.urlProtocolDidFinishLoading(self)
    }

    @MainActor private static func reply(to request: URLRequest) -> Data? {
        guard let body = request.httpBodyStream, let answer = request.value(forHTTPHeaderField: "Story").flatMap({ answers[$0] }) else { return nil }
        body.open()
        defer { body.close() }
        guard let call = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let method = call["method"] as? String else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "result": answer(method, call["params"] as? [String: Any] ?? [:])])
    }
}

/// L'état d'un faux appelé depuis une fermeture `@Sendable` (un transport HTTP) : un `Mutex`, qu'une fermeture qui
/// s'échappe ne peut pas capturer seul.
nonisolated final class Locked<State: Sendable>: Sendable {
    private let state: Mutex<State>

    init(_ state: State) { self.state = Mutex(state) }

    func withLock<R: Sendable>(_ body: (inout State) -> R) -> R { state.withLock { body(&$0) } }
}
