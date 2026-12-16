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
    private let defaultsSuite: String
    private let defaults: UserDefaults

    var historyRequestCount: Int { currentSocket.historyCount }
    var sessionsListCount: Int { currentSocket.sessionsListCount }

    private init(
        client: GatewayClient, store: ChatStore,
        currentSocket: HarnessSocket, secondSocket: HarnessSocket,
        defaultsSuite: String, defaults: UserDefaults
    ) {
        self.client = client
        self.store = store
        self.currentSocket = currentSocket
        self.secondSocket = secondSocket
        self.defaultsSuite = defaultsSuite
        self.defaults = defaults
    }

    static func connected(autoReplyInitialSessions: Bool = true) async throws -> StoreHarness {
        let suite = "omarchik.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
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
        let store = ChatStore(gateway: client, diagnostics: SilentDiagnostics(), defaults: defaults)
        let harness = StoreHarness(
            client: client, store: store,
            currentSocket: first, secondSocket: second,
            defaultsSuite: suite, defaults: defaults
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
        Task {
            socket.emit(
                #"{"type":"event","event":"connect.challenge","payload":{"nonce":"fixture-nonce","ts":123456789}}"#
            )
            if let connect = try? await nextRequest(method: "connect", on: socket) {
                socket.emit(
                    """
                    {"type":"res","id":"\(connect.id)","ok":true,"payload":{"type":"hello-ok","protocol":4,
                    "auth":{"deviceToken":"REDACTED_TEST_TOKEN"},"policy":{"maxPayload":10485760,
                    "maxBufferedBytes":33554432,"tickIntervalMs":30000}}}
                    """
                )
            }
        }
    }

    func nextRequest(method: String, on socket: HarnessSocket? = nil) async throws -> HarnessRequest {
        try await (socket ?? currentSocket).nextRequest(method: method)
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
            #""sessionKey":"\#(session)""#,
            #""runId":"\#(runId)""#,
            #""seq":\#(seq)"#,
            #""state":"\#(state)""#
        ]
        if let deltaText { parts.append(#""deltaText":"\#(deltaText)""#) }
        if let messageJSON { parts.append(#""message":\#(messageJSON)"#) }
        currentSocket.emit(
            #"{"type":"event","event":"chat","seq":\#(seq),"payload":{\#(parts.joined(separator: ","))}}"#)
    }

    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for store condition")
                throw GatewayError.timedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func stop() async {
        startTask?.cancel()
        startTask = nil
        await client.stop()
        currentSocket.close()
        secondSocket.close()
        defaults.removePersistentDomain(forName: defaultsSuite)
    }
}

struct HarnessRequest: Sendable {
    let id: String
    let method: String
    let sessionKey: String?
}

final class HarnessSocket: WebSocketTransport {
    private let messages = AsyncThrowingStream<Data, any Error>.makeStream()
    private let historyCounter = Mutex(0)
    private let sessionsCounter = Mutex(0)
    private let buffered = Mutex<[HarnessRequest]>([])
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
        buffered.withLock { $0.append(HarnessRequest(id: id, method: method, sessionKey: sessionKey)) }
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

    func nextRequest(method: String) async throws -> HarnessRequest {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let found = buffered.withLock({ list -> HarnessRequest? in
                guard let index = list.firstIndex(where: { $0.method == method }) else { return nil }
                return list.remove(at: index)
            }) {
                return found
            }
            if closed.withLock({ $0 }) { throw GatewayError.disconnected }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw GatewayError.timedOut
    }
}
