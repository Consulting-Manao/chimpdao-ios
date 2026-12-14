import Foundation

/// Le RPC public de mainnet répond 429 (`retry-after: 4`) quand l'adresse IP dépasse son quota, et accepte la même
/// requête quelques secondes plus tard (relevé le 2026-12-14). Le SDK perd le code HTTP : un 429 devenait une panne
/// ordinaire, et l'onglet Grow, qui lit tous ses protocoles d'un coup, affichait « isn't answering » jusqu'au Retry.
///
/// Une seule porte pour tout le RPC : après un 429, chaque requête attend sa réouverture, sinon elles repartiraient
/// ensemble et seraient refusées de nouveau. Le délai est celui du serveur de frais (`WorkerFeeSigner.retryDelay`), dans
/// le budget d'un appel (`SorobanClient.callTimeout`) ; au-delà, le 429 remonte tel quel. Seul un 429 est renvoyé :
/// il vient du limiteur, avant le RPC, donc renvoyer `sendTransaction` ne soumet rien deux fois.
actor RPCGate {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias Sleep = @Sendable (Duration) async throws -> Void

    static let shared: RPCGate = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = SorobanClient.callTimeout
        let session = URLSession(configuration: configuration)
        return RPCGate(transport: { try await session.data(for: $0) })
    }()

    private let transport: Transport
    private let sleep: Sleep
    private let clock = ContinuousClock()
    private var opensAt: ContinuousClock.Instant?

    init(transport: @escaping Transport, sleep: @escaping Sleep = { try await Task.sleep(for: $0) }) {
        self.transport = transport
        self.sleep = sleep
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var waited: Duration = .zero
        while true {
            if let opensAt, opensAt > clock.now { try await sleep(opensAt - clock.now) }
            let (data, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 429 else { return (data, response) }
            let delay = WorkerFeeSigner.retryDelay(retryAfter: http.value(forHTTPHeaderField: "retry-after"))
            waited += delay
            guard waited <= .seconds(SorobanClient.callTimeout) else { return (data, response) }
            opensAt = max(opensAt ?? clock.now, clock.now + delay)
        }
    }
}

/// Le transport de `SorobanClient.session` : chaque requête du SDK passe par `RPCGate.shared`.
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
