import Foundation

actor GatewayClient {
    typealias SocketFactory = @Sendable (URL) -> any WebSocketTransport
    typealias AuthRejectionRecorder = @Sendable (GatewayEndpoint, UUID?) async -> Void

    private struct Pending {
        let continuation: CheckedContinuation<Data, any Error>
        let timeout: Task<Void, Never>
    }

    struct Link {
        let id = UUID()
        let connectID = UUID().uuidString
        let socket: any WebSocketTransport
        let opened = ContinuousClock.now
        var lastFrame = ContinuousClock.now
        var challenged = false
        var ready = false
    }

    private let credentials: any CredentialStore
    private let makeSocket: SocketFactory
    private let diagnostics: any DiagnosticsSink
    private let version: String
    let probeFreshnessWindow: Duration
    let probeTimeout: Duration
    let challengeTimeout: Duration
    let handshakeTimeout: Duration
    let connectingAge: @Sendable (ContinuousClock.Instant) -> Duration

    private var subscribers: [UUID: AsyncStream<GatewayObservation>.Continuation] = [:]
    private var pending: [String: Pending] = [:]
    var link: Link?
    private var runner: Task<Void, Never>?
    var generation = UUID()
    var endpoint: GatewayEndpoint?
    var credentialAttempt: UUID?
    private var bootstrapToken: String?
    var state: ConnectionState = .disconnected
    private var policy = GatewayPolicy.fallback
    var sleepingBackoff = false
    var retryAfterMs: Int?
    var rateLimitedUntil: ContinuousClock.Instant?
    var authRejectionRecorder: AuthRejectionRecorder?
    var activeProbe: ActiveProbe?
    var probePingTask: Task<Void, Never>?
    var probeTimeoutTask: Task<Void, Never>?

    init(
        credentials: any CredentialStore = KeychainCredentials(),
        diagnostics: any DiagnosticsSink = SilentDiagnostics(),
        version: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
        probeFreshnessWindow: Duration = .seconds(2),
        probeTimeout: Duration = .milliseconds(2_500),
        challengeTimeout: Duration = .seconds(10),
        handshakeTimeout: Duration = .seconds(30),
        makeSocket: @escaping SocketFactory = { URLSessionWebSocketTransport(url: $0) },
        connectingAge: @escaping @Sendable (ContinuousClock.Instant) -> Duration = { $0.duration(to: .now) }
    ) {
        self.credentials = credentials
        self.diagnostics = diagnostics
        self.version = version
        self.probeFreshnessWindow = probeFreshnessWindow
        self.probeTimeout = probeTimeout
        self.challengeTimeout = challengeTimeout
        self.handshakeTimeout = handshakeTimeout
        self.connectingAge = connectingAge
        self.makeSocket = makeSocket
    }

    func updates() -> AsyncStream<GatewayObservation> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<GatewayObservation>.makeStream()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        subscribers[id] = continuation
        continuation.yield(
            GatewayObservation(endpoint: endpoint, update: .connection(state, policy), attemptID: credentialAttempt))
        return stream
    }

    func hasDeviceToken(for endpoint: GatewayEndpoint) throws -> Bool {
        try credentials.prepareInstall()
        return try credentials.read(DeviceIdentity.tokenAccount(origin: endpoint.origin)) != nil
    }

    func connect(to endpoint: GatewayEndpoint, token: String? = nil, attemptID: UUID? = nil) {
        bootstrapToken = token
        self.endpoint = endpoint
        credentialAttempt = attemptID
        diagnostics.record(.host(endpoint.origin))
        restart()
    }

    func retry() { restart() }
    func setAuthRejectionRecorder(_ recorder: AuthRejectionRecorder?) { authRejectionRecorder = recorder }

    func forget(_ endpoint: GatewayEndpoint) throws {
        try credentials.prepareInstall()
        try credentials.remove(DeviceIdentity.tokenAccount(origin: endpoint.origin))
        stop()
        self.endpoint = nil
        credentialAttempt = nil
        bootstrapToken = nil
        transition(.disconnected)
    }

    func historyImage(
        _ source: String, sessionKey: String, messageID: String, variant: GatewayImageVariant = .thumbnail
    ) async throws -> Data {
        guard state == .connected, let endpoint,
            let stored = try credentials.read(DeviceIdentity.tokenAccount(origin: endpoint.origin)),
            let token = String(bytes: stored, encoding: .utf8), !token.isEmpty
        else { throw GatewayError.disconnected }
        let version = generation
        let image = try await GatewayMedia.image(
            source: source, sessionKey: sessionKey, messageID: messageID,
            endpoint: endpoint, deviceToken: token, variant: variant
        )
        guard version == generation else { throw GatewayError.disconnected }
        return image
    }

    func request<Parameters: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: GatewayMethod, _ params: Parameters
    ) async throws -> Result {
        guard let link, link.ready else { throw GatewayError.disconnected }
        if activeProbe != nil, Self.isMutating(method) { throw GatewayError.disconnected }
        let id = UUID().uuidString
        let encoded = try GatewayRequest.encode(id: id, method: method, params: params)
        guard encoded.count <= policy.maxPayload else { throw GatewayError.frameTooLarge }
        let started = ContinuousClock.now
        do {
            let frame: Data = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    let timeout = Task { [weak self] in
                        do {
                            try await Task.sleep(for: .seconds(30))
                            await self?.failRequest(id, with: GatewayError.timedOut)
                        } catch {}
                    }
                    pending[id] = Pending(continuation: continuation, timeout: timeout)
                    Task { await self.send(encoded, request: id, mutating: Self.isMutating(method), on: link) }
                }
            } onCancel: {
                Task { await self.failRequest(id, with: CancellationError()) }
            }
            let response = try JSONDecoder().decode(ResponsePayload<Result>.self, from: frame)
            let result = try response.value()
            logRPC(method, started: started, failure: nil)
            return result
        } catch {
            logRPC(method, started: started, failure: .init(error))
            throw error
        }
    }

    var tickDeadline: Duration {
        let interval = Duration.milliseconds(policy.tickIntervalMs)
        return max(.seconds(30), interval + interval)
    }

    func restart() {
        stop()
        guard let endpoint else { return }
        transition(.connecting)
        let generation = self.generation
        runner = Task { [weak self] in await self?.run(endpoint: endpoint, generation: generation) }
    }

    func stop() {
        generation = UUID()
        sleepingBackoff = false
        retryAfterMs = nil
        rateLimitedUntil = nil
        clearProbe()
        runner?.cancel()
        runner = nil
        endLink()
    }

    private func run(endpoint: GatewayEndpoint, generation: UUID) async {
        var backoff = 1
        while !Task.isCancelled, self.generation == generation {
            do {
                try credentials.prepareInstall()
                let account = DeviceIdentity.tokenAccount(origin: endpoint.origin)
                let token = try authToken(account: account)
                let socket = makeSocket(endpoint.url)
                let link = Link(socket: socket)
                self.link = link
                transition(.connecting)
                socket.open()
                try await runLink(link, token: token, account: account)
            } catch {
                guard self.generation == generation, !Task.isCancelled else { return }
                if link?.ready == true { backoff = 1 }
                endLink()
                let failure = Self.connectionFailure(error)
                if failure == .pairingRequired {
                    transition(.pairingPending)
                    return
                }
                if !failure.connectionCanRetry {
                    transition(.failed(failure.localizedDescription))
                    return
                }
                transition(.connecting)
                let hint = failure == .rateLimited ? retryAfterMs : nil
                retryAfterMs = nil
                let delay = Duration.milliseconds(max(backoff * 1_000 + Int.random(in: 0...250), hint ?? 0))
                sleepingBackoff = true
                if failure == .rateLimited, hint != nil { rateLimitedUntil = ContinuousClock.now.advanced(by: delay) }
                defer {
                    if self.generation == generation { (sleepingBackoff, rateLimitedUntil) = (false, nil) }
                }
                do { try await Task.sleep(for: delay) } catch { return }
                if self.generation == generation { (sleepingBackoff, rateLimitedUntil) = (false, nil) }
                backoff = min(backoff * 2, 30)
            }
        }
    }

    private func authToken(account: String) throws -> AuthToken {
        if let bootstrapToken, !bootstrapToken.isEmpty { return .bootstrap(bootstrapToken) }
        guard let bytes = try credentials.read(account),
            let stored = String(bytes: bytes, encoding: .utf8), !stored.isEmpty
        else { throw GatewayError.authentication }
        return .device(stored)
    }

    private func runLink(_ link: Link, token: AuthToken, account: String) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.receive(link, token: token, account: account) }
            group.addTask { try await self.watch(link.id) }
            group.addTask {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(15))
                    try await link.socket.ping()
                }
            }
            defer {
                link.socket.close()
                group.cancelAll()
                if self.link?.id == link.id { failPendingRequests() }
            }
            try await group.next()
        }
    }

    private func watch(_ id: UUID) async throws {
        while let link, link.id == id {
            let age = connectingAge(link.opened)
            if link.ready {
                if link.lastFrame.duration(to: .now) >= tickDeadline { throw GatewayError.timedOut }
            } else if age >= handshakeTimeout || (!link.challenged && age >= challengeTimeout) {
                throw GatewayError.timedOut
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private func receive(_ running: Link, token: AuthToken, account: String) async throws {
        let decoder = JSONDecoder()
        while !Task.isCancelled {
            let data = try await running.socket.receive()
            guard link?.id == running.id else { return }
            link?.lastFrame = .now
            if link?.ready == true {
                completeProbeOnInboundFrame(linkID: running.id)
            }
            let header = try decoder.decode(FrameHeader.self, from: data)
            if link?.ready == true {
                try handleFrame(data, header: header, decoder: decoder)
            } else {
                try await handshake(data, header: header, running: running, token: token, account: account)
            }
        }
    }

    private func handshake(
        _ data: Data, header: FrameHeader, running: Link, token: AuthToken, account: String
    ) async throws {
        let decoder = JSONDecoder()
        if header.type == .event, header.event == "connect.challenge", link?.challenged == false {
            let challenge = try decoder.decode(EventPayload<ConnectChallenge>.self, from: data).payload
            guard !challenge.nonce.isEmpty else { throw GatewayError.invalidResponse }
            link?.challenged = true
            diagnostics.record(.handshake(.challenge))
            let key = try DeviceIdentity.privateKey(in: credentials)
            let payload = try DeviceIdentity.connect(challenge: challenge, token: token, key: key, version: version)
            let request = try GatewayRequest.encode(id: running.connectID, method: .connect, params: payload)
            try await running.socket.send(request)
            return
        }
        guard header.type == .res, header.id == running.connectID, link?.challenged == true else { return }
        let response: ResponsePayload<Hello>
        do {
            response = try decoder.decode(ResponsePayload<Hello>.self, from: data)
        } catch is DecodingError {
            throw GatewayError.invalidResponse
        }
        let hello: Hello
        do {
            hello = try response.value()
        } catch GatewayError.authentication {
            if case .device = token { await recordAuthRejection(for: running) }
            throw GatewayError.authentication
        } catch GatewayError.rateLimited {
            retryAfterMs = response.error?.retryDelayMs
            throw GatewayError.rateLimited
        }
        guard hello.type == "hello-ok", hello.protocol == AppMetadata.gatewayProtocolVersion else {
            throw GatewayError.unsupportedProtocol
        }
        guard hello.policy.maxPayload > 0, hello.policy.maxBufferedBytes > 0, hello.policy.tickIntervalMs > 0
        else { throw GatewayError.invalidResponse }
        if let deviceToken = hello.auth?.deviceToken, !deviceToken.isEmpty {
            try credentials.save(Data(deviceToken.utf8), account: account)
            bootstrapToken = nil
        }
        policy = hello.policy
        running.socket.setReceiveLimit(policy.receiveLimit)
        link?.ready = true
        diagnostics.record(.handshake(.ready))
        transition(.connected)
    }

    private func handleFrame(_ data: Data, header: FrameHeader, decoder: JSONDecoder) throws {
        if header.type == .res, let id = header.id {
            if let waiter = pending.removeValue(forKey: id) {
                waiter.timeout.cancel()
                waiter.continuation.resume(returning: data)
            }
            return
        }
        guard header.type == .event else { return }
        if header.event == "chat", let chat = try? decoder.decode(EventPayload<ChatEvent>.self, from: data).payload {
            diagnostics.record(.chat(chat.state, sequence: chat.seq, bytes: data.count))
            emit(.chat(chat))
        }
        if header.event == "shutdown" { throw GatewayError.disconnected }
    }

    private func send(_ data: Data, request: String, mutating: Bool, on link: Link) async {
        guard self.link?.id == link.id, pending[request] != nil else { return }
        if mutating, activeProbe != nil { return failRequest(request, with: GatewayError.disconnected) }
        do { try await link.socket.send(data) } catch {
            failRequest(request, with: GatewayError.disconnected)
            link.socket.close()
        }
    }

    private func endLink() {
        clearProbe()
        link?.socket.close()
        link = nil
        failPendingRequests()
    }

    private func failPendingRequests() {
        let inFlight = pending
        pending.removeAll()
        for waiter in inFlight.values {
            waiter.timeout.cancel()
            waiter.continuation.resume(throwing: GatewayError.disconnected)
        }
    }

    private func failRequest(_ id: String, with error: any Error) {
        guard let waiter = pending.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume(throwing: error)
    }

    private func transition(_ next: ConnectionState) {
        guard state != next else { return }
        state = next
        diagnostics.record(.connection(next))
        emit(.connection(next, policy))
    }

    func emit(_ update: GatewayUpdate) {
        let observation = GatewayObservation(endpoint: endpoint, update: update, attemptID: credentialAttempt)
        for subscriber in subscribers.values { subscriber.yield(observation) }
    }

    private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }

    private func logRPC(
        _ method: GatewayMethod, started: ContinuousClock.Instant, failure: DiagnosticEvent.RPCFailure?
    ) {
        let elapsed = started.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        diagnostics.record(.rpc(method, milliseconds: milliseconds, failure: failure))
    }
}
