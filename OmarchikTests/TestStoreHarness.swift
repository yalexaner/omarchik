import Foundation
import Synchronization
import Testing

@testable import Omarchik

@MainActor
final class StoreHarness {
    let client: GatewayClient
    let store: ChatStore
    let secondSocket: HarnessSocket
    let currentSocket: HarnessSocket
    private var startTask: Task<Void, Never>?
    private var handshakeTasks: [Task<Void, Never>] = []
    private let defaultsSuite: String
    private let defaults: UserDefaults
    let cacheRoot: URL
    let cache: OfflineChatCache

    var historyRequestCount: Int { currentSocket.historyCount }
    var sessionsListCount: Int { currentSocket.sessionsListCount }

    private init(
        client: GatewayClient, store: ChatStore,
        currentSocket: HarnessSocket, secondSocket: HarnessSocket,
        defaultsSuite: String, defaults: UserDefaults,
        cacheRoot: URL, cache: OfflineChatCache
    ) {
        self.client = client
        self.store = store
        self.currentSocket = currentSocket
        self.secondSocket = secondSocket
        self.defaultsSuite = defaultsSuite
        self.defaults = defaults
        self.cacheRoot = cacheRoot
        self.cache = cache
    }

    static func connected(autoReplyInitialSessions: Bool = true) async throws -> StoreHarness {
        let suite = "omarchik.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let cacheRoot = FileManager.default.temporaryDirectory.appending(path: "omarchik-cache-\(UUID().uuidString)")
        let cache = OfflineChatCache(root: cacheRoot)
        let endpoint = try GatewayEndpoint("wss://example.com")
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let credentials = TestCredentials()
        let account = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        credentials.save(Data("REDACTED_TEST_TOKEN".utf8), account: account)

        let first = HarnessSocket()
        let second = HarnessSocket()
        let pool = Mutex([first, second])
        let client = GatewayClient(credentials: credentials) { _ in
            pool.withLock { $0.isEmpty ? HarnessSocket() : $0.removeFirst() }
        }
        let store = ChatStore(gateway: client, diagnostics: SilentDiagnostics(), cache: cache, defaults: defaults)
        let harness = StoreHarness(
            client: client, store: store,
            currentSocket: first, secondSocket: second,
            defaultsSuite: suite, defaults: defaults,
            cacheRoot: cacheRoot, cache: cache
        )
        harness.startTask = Task { await store.start() }
        do {
            harness.completeHandshake(on: first)
            let deadline = ContinuousClock.now + .seconds(5)
            while store.connectionState != .connected {
                if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
                try await Task.sleep(for: .milliseconds(10))
            }
            if autoReplyInitialSessions {
                let req = try await harness.nextRequest(method: "sessions.list", on: first)
                first.replyJSON(id: req.id, payload: #"{"sessions":[]}"#)
            }
            return harness
        } catch {
            await harness.stop()
            throw error
        }
    }

    static func withConnected(
        autoReplyInitialSessions: Bool = true,
        _ body: @MainActor (StoreHarness) async throws -> Void
    ) async throws {
        let harness = try await connected(autoReplyInitialSessions: autoReplyInitialSessions)
        do {
            try await body(harness)
            await harness.stop()
        } catch {
            await harness.stop()
            throw error
        }
    }

    func completeHandshake(on socket: HarnessSocket) {
        let task = Task {
            guard !Task.isCancelled else { return }
            socket.emit(
                #"{"type":"event","event":"connect.challenge","payload":{"nonce":"fixture-nonce","ts":123456789}}"#
            )
            if let connect = try? await nextRequest(method: "connect", on: socket), !Task.isCancelled {
                socket.emit(
                    """
                    {"type":"res","id":"\(connect.id)","ok":true,"payload":{"type":"hello-ok","protocol":4,
                    "auth":{"deviceToken":"REDACTED_TEST_TOKEN"},"policy":{"maxPayload":10485760,
                    "maxBufferedBytes":33554432,"tickIntervalMs":30000}}}
                    """
                )
            }
        }
        handshakeTasks.append(task)
    }

    func nextRequest(
        method: String, on socket: HarnessSocket? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> HarnessRequest {
        try await (socket ?? currentSocket).nextRequest(method: method, sourceLocation: sourceLocation)
    }

    func replyJSON(id: String, payload: String, on socket: HarnessSocket? = nil) {
        (socket ?? currentSocket).replyJSON(id: id, payload: payload)
    }

    func replyError(id: String, code: String = "REJECTED", on socket: HarnessSocket? = nil) {
        (socket ?? currentSocket).replyError(id: id, code: code)
    }

    func replyHistory(id: String, messages: String, inFlightRun: String? = nil, on socket: HarnessSocket? = nil) {
        (socket ?? currentSocket).replyHistory(id: id, messages: messages, inFlightRun: inFlightRun)
    }

    func emitChat(
        session: String, runId: String, seq: Int, state: String,
        deltaText: String? = nil, messageJSON: String? = nil
    ) {
        var parts = [
            #""sessionKey":"\#(session)""#, #""runId":"\#(runId)""#, #""seq":\#(seq)"#, #""state":"\#(state)""#
        ]
        if let deltaText { parts.append(#""deltaText":"\#(deltaText)""#) }
        if let messageJSON { parts.append(#""message":\#(messageJSON)"#) }
        currentSocket.emit(
            #"{"type":"event","event":"chat","seq":\#(seq),"payload":{\#(parts.joined(separator: ","))}}"#)
    }

    func waitUntil(
        sourceLocation: SourceLocation = #_sourceLocation, _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for store condition", sourceLocation: sourceLocation)
                throw GatewayError.timedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func overwriteV1Transcript(_ transcript: CachedTranscript) {
        guard let enumerator = FileManager.default.enumerator(at: cacheRoot, includingPropertiesForKeys: nil) else {
            return
        }
        let skipped = Set(["sessions.json", "excluded-sessions.json"])
        for case let url as URL in enumerator
        where url.pathExtension == "json" && !skipped.contains(url.lastPathComponent) {
            if let data = try? JSONEncoder().encode(transcript) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func stop() async {
        let task = startTask
        startTask = nil
        let handshakes = handshakeTasks
        handshakeTasks.removeAll()
        task?.cancel()
        for handshake in handshakes { handshake.cancel() }
        await task?.value
        for handshake in handshakes { await handshake.value }
        await client.stop()
        currentSocket.close()
        secondSocket.close()
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: cacheRoot)
    }
}

struct HarnessRequest: Sendable {
    let id: String
    let method: String
    let sessionKey: String?
    var cursor: String?
    var offset: Int?
    var limit: Int?
}

final class HarnessSocket: WebSocketTransport {
    private let messages = AsyncThrowingStream<Data, any Error>.makeStream()
    private let historyCounter = Mutex(0)
    private let sessionsCounter = Mutex(0)
    private let buffered = Mutex<[(request: HarnessRequest, enqueuedAt: ContinuousClock.Instant)]>([])
    private let closed = Mutex(false)

    var historyCount: Int { historyCounter.withLock { $0 } }
    var sessionsListCount: Int { sessionsCounter.withLock { $0 } }

    func open() {}
    func close() {
        closed.withLock { $0 = true }
        messages.continuation.finish(throwing: GatewayError.disconnected)
    }

    func send(_ data: Data) async throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = object["id"] as? String,
            let method = object["method"] as? String
        else { return }
        if method == "chat.history" { historyCounter.withLock { $0 += 1 } }
        if method == "sessions.list" { sessionsCounter.withLock { $0 += 1 } }
        let params = object["params"] as? [String: Any]
        let sessionKey = (params?["sessionKey"] as? String) ?? (params?["key"] as? String)
        let req = HarnessRequest(
            id: id, method: method, sessionKey: sessionKey,
            cursor: params?["cursor"] as? String,
            offset: params?["offset"] as? Int,
            limit: params?["limit"] as? Int
        )
        buffered.withLock { $0.append((req, ContinuousClock.now)) }
    }

    func receive() async throws -> Data {
        var iter = messages.stream.makeAsyncIterator()
        guard let next = try await iter.next() else { throw GatewayError.disconnected }
        return next
    }

    func ping() async throws {}
    func setReceiveLimit(_ bytes: Int) {}

    func emit(_ json: String) { messages.continuation.yield(Data(json.utf8)) }

    func replyJSON(id: String, payload: String) {
        emit(#"{"type":"res","id":"\#(id)","ok":true,"payload":\#(payload)}"#)
    }

    func replyError(id: String, code: String = "REJECTED") {
        emit(#"{"type":"res","id":"\#(id)","ok":false,"error":{"code":"\#(code)"}}"#)
    }

    func replyHistory(id: String, messages: String, inFlightRun: String? = nil) {
        let active = inFlightRun.map { #","inFlightRun":\#($0)"# } ?? ""
        replyJSON(id: id, payload: #"{"messages":\#(messages)\#(active)}"#)
    }

    func nextRequest(
        method: String, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> HarnessRequest {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let expired = ContinuousClock.now >= deadline
            if let found = buffered.withLock({ list -> HarnessRequest? in
                guard
                    let index = list.firstIndex(where: {
                        $0.request.method == method && $0.enqueuedAt <= deadline
                    })
                else { return nil }
                return list.remove(at: index).request
            }) {
                return found
            }
            if Task.isCancelled { throw CancellationError() }
            if closed.withLock({ $0 }) { throw GatewayError.disconnected }
            if expired {
                Issue.record("Timed out waiting for \(method) request", sourceLocation: sourceLocation)
                throw GatewayError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

final class ProbeSocket: WebSocketTransport {
    enum PingMode: Sendable { case immediate, manual }

    private let pingMode: PingMode
    private let messages = AsyncThrowingStream<Data, any Error>.makeStream()
    private let buffered = Mutex<[(request: HarnessRequest, enqueuedAt: ContinuousClock.Instant)]>([])
    private let pings = Mutex(0)
    private let sent = Mutex(0)
    private let sessions = Mutex(0)
    private let closedFlag = Mutex(false)
    private let openedFlag = Mutex(false)
    private let pingState = Mutex<(draining: Bool, waiters: [CheckedContinuation<Void, any Error>])>((false, []))

    var pingCount: Int { pings.withLock { $0 } }
    var sentCount: Int { sent.withLock { $0 } }
    var sessionsListCount: Int { sessions.withLock { $0 } }
    var isClosed: Bool { closedFlag.withLock { $0 } }
    var isOpened: Bool { openedFlag.withLock { $0 } }

    init(pingMode: PingMode = .immediate) { self.pingMode = pingMode }

    func open() { openedFlag.withLock { $0 = true } }
    func close() {
        closedFlag.withLock { $0 = true }
        messages.continuation.finish(throwing: GatewayError.disconnected)
    }

    func send(_ data: Data) async throws {
        sent.withLock { $0 += 1 }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = object["id"] as? String, let method = object["method"] as? String
        else { return }
        if method == "sessions.list" { sessions.withLock { $0 += 1 } }
        buffered.withLock { $0.append((HarnessRequest(id: id, method: method, sessionKey: nil), ContinuousClock.now)) }
    }

    func receive() async throws -> Data {
        var iter = messages.stream.makeAsyncIterator()
        guard let next = try await iter.next() else { throw GatewayError.disconnected }
        return next
    }

    func ping() async throws {
        switch pingMode {
        case .immediate:
            pings.withLock { $0 += 1 }
        case .manual:
            try await withCheckedThrowingContinuation { cont in
                let shouldResume = pingState.withLock { state -> Bool in
                    if state.draining { return true }
                    state.waiters.append(cont)
                    return false
                }
                if shouldResume {
                    cont.resume(throwing: GatewayError.disconnected)
                } else {
                    pings.withLock { $0 += 1 }
                }
            }
        }
    }

    func waitForPing(count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while pings.withLock({ $0 }) < count {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func resolvePing() { resumePings(markDraining: false, error: nil) }
    func failPing() { resumePings(markDraining: false, error: GatewayError.disconnected) }
    func drainPings() { resumePings(markDraining: true, error: GatewayError.disconnected) }

    private func resumePings(markDraining: Bool, error: (any Error)?) {
        let waiters = pingState.withLock { state -> [CheckedContinuation<Void, any Error>] in
            if markDraining { state.draining = true }
            let current = state.waiters
            state.waiters.removeAll()
            return current
        }
        for waiter in waiters {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
    }

    func setReceiveLimit(_ bytes: Int) {}
    func emit(_ json: String) { messages.continuation.yield(Data(json.utf8)) }
    func replyJSON(id: String, payload: String) {
        emit(#"{"type":"res","id":"\#(id)","ok":true,"payload":\#(payload)}"#)
    }

    func nextRequest(
        method: String, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> HarnessRequest {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let expired = ContinuousClock.now >= deadline
            if let found = buffered.withLock({ list -> HarnessRequest? in
                guard
                    let index = list.firstIndex(where: {
                        $0.request.method == method && $0.enqueuedAt <= deadline
                    })
                else { return nil }
                return list.remove(at: index).request
            }) {
                return found
            }
            if Task.isCancelled { throw CancellationError() }
            if closedFlag.withLock({ $0 }) { throw GatewayError.disconnected }
            if expired {
                Issue.record("Timed out waiting for \(method) request", sourceLocation: sourceLocation)
                throw GatewayError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
