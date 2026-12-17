import Foundation

/// Le RPC public de mainnet répond 429 (`retry-after: 4`) quand l'adresse IP dépasse son quota, et accepte la même
/// requête quelques secondes plus tard (relevé le 2026-12-14). Le SDK perd le code HTTP : un 429 devenait une panne
/// ordinaire, et l'onglet Grow, qui lit chaque tiroir de chaque protocole d'un coup (quelques dizaines de lectures),
/// affichait « isn't answering » jusqu'au Retry.
///
/// Une seule porte pour tout le RPC. Au plus `inFlightLimit` requêtes en vol : une rafale part par vagues au lieu de
/// partir d'un bloc, à la première lecture comme à la réouverture. Après un 429, la porte reste fermée le délai demandé (`retryDelay`) puis la même requête repart. Une requête attend au plus
/// `waitBudget` après son entrée (file et 429 compris), puis a `SorobanClient.callTimeout` pour son aller-retour : la
/// session de l'app lui laisse les deux (`sessionTimeout`). Le délai de la session court dès l'entrée dans la porte
/// (vérifié : URLSession le compte aussi pour un `URLProtocol`) ; avec 15 s seulement, une rafale en file tombait en
/// « timed out » sans être partie. Au-delà de `waitBudget`, le 429 remonte tel quel. Seul un 429 est renvoyé : il vient
/// du limiteur, avant le RPC, donc renvoyer `sendTransaction` ne soumet rien deux fois.
actor RPCGate {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias Sleep = @Sendable (Duration) async throws -> Void
    typealias Now = @Sendable () -> ContinuousClock.Instant

    static let inFlightLimit = 6
    static let waitBudget: Duration = .seconds(30)
    /// Le délai de la session de l'app : l'attente dans la porte, puis l'aller-retour.
    nonisolated static let sessionTimeout = TimeInterval(waitBudget.components.seconds) + SorobanClient.callTimeout

    static let shared: RPCGate = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = SorobanClient.callTimeout
        let session = URLSession(configuration: configuration)
        return RPCGate(transport: { try await session.data(for: $0) })
    }()

    private let transport: Transport
    private let sleep: Sleep
    private let now: Now
    private var opensAt: ContinuousClock.Instant?
    private var inFlight = 0
    private var queue: [CheckedContinuation<Void, Never>] = []

    init(transport: @escaping Transport, sleep: @escaping Sleep = { try await Task.sleep(for: $0) }, now: @escaping Now = { .now }) {
        self.transport = transport
        self.sleep = sleep
        self.now = now
    }

    /// `retry-after` n'est pris que s'il vaut plus de 0 (plafonné à 10 s) ; absent, nul ou illisible : 5 s.
    nonisolated static func retryDelay(retryAfter: String?) -> Duration {
        guard let value = retryAfter.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), value > 0, value.isFinite else {
            return .seconds(5)
        }
        return .milliseconds(Int(min(value, 10) * 1000))
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let deadline = now() + Self.waitBudget
        // Une place libérée passe directement à la requête suivante (`inFlight` ne bouge pas).
        if inFlight < Self.inFlightLimit { inFlight += 1 } else { await withCheckedContinuation { queue.append($0) } }
        defer { if queue.isEmpty { inFlight -= 1 } else { queue.removeFirst().resume() } }
        while true {
            if let opensAt, opensAt > now() { try await sleep(opensAt - now()) }
            let (data, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 429 else { return (data, response) }
            let reopen = max(opensAt ?? now(), now() + Self.retryDelay(retryAfter: http.value(forHTTPHeaderField: "retry-after")))
            guard reopen <= deadline else { return (data, response) }
            opensAt = reopen
        }
    }
}

/// Le transport de `SorobanClient.session` : chaque requête du SDK passe par `RPCGate.shared`. `@unchecked` : URLProtocol
/// n'est pas `Sendable`, et URLSession appelle `startLoading` et `stopLoading`, seuls à toucher `loading`, sur un même fil.
nonisolated final class RPCGateProtocol: URLProtocol, @unchecked Sendable {
    private var loading: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var request = request
        // URLSession remet le corps d'un POST en flux avant de le confier à un URLProtocol.
        if request.httpBody == nil, let stream = request.httpBodyStream {
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 16_384)
            stream.open()
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
            stream.close()
            request.httpBodyStream = nil
            request.httpBody = body
        }
        loading = Task {
            do {
                let (data, response) = try await RPCGate.shared.send(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() { loading?.cancel() }
}
