import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import Omarchik

struct GatewayTests {
    @Test func endpointNormalizesOriginAndRejectsCredentialBearingURLs() throws {
        let endpoint = try GatewayEndpoint(" WSS://Example.COM:443/base///?debug=1#fragment ")
        #expect(endpoint.url.absoluteString == "wss://example.com/base")
        #expect(endpoint.origin == "wss://example.com")
        #expect(try GatewayEndpoint("wss://[::1]:9443/ws").origin == "wss://[::1]:9443")
        #expect(try GatewayEndpoint("wss://example.com/ws:123").url.absoluteString == "wss://example.com/ws:123")
        #expect(throws: GatewayError.invalidEndpoint) { try GatewayEndpoint("ws://example.com") }
        #expect(throws: GatewayError.invalidEndpoint) { try GatewayEndpoint("wss://secret@example.com") }
        #expect(throws: GatewayError.invalidEndpoint) { try GatewayEndpoint("wss://example.com:/ws") }
        #expect(throws: GatewayError.invalidEndpoint) { try GatewayEndpoint("wss://[::1]:/ws") }
        #expect(throws: GatewayError.invalidEndpoint) {
            try GatewayEndpoint("wss://example.com:99999999999999999999/ws")
        }
        #expect(throws: GatewayError.invalidEndpoint) {
            try GatewayEndpoint("wss://[::1]:99999999999999999999/ws")
        }
        #expect(throws: GatewayError.invalidEndpoint) { try GatewayEndpoint("wss://example.com:65536/ws") }
        #expect(throws: GatewayError.invalidEndpoint) { try GatewayEndpoint("wss://example.com:0/ws") }
    }

    @Test func handshakeSignsExactlyTheTokenSentWithNativeMetadata() throws {
        let challenge = try JSONDecoder().decode(
            ConnectChallenge.self, from: Data(#"{"nonce":"fixture-nonce","ts":123456789}"#.utf8))
        let key = Curve25519.Signing.PrivateKey()
        let credentials: [AuthToken] = [.bootstrap("REDACTED_TEST_TOKEN"), .device("REDACTED_DEVICE_TOKEN")]
        let scopes = ["operator.read", "operator.write", "operator.admin"]
        for token in credentials {
            let frame = try DeviceIdentity.connect(challenge: challenge, token: token, key: key, version: "1.0")
            let expected = [
                "v3", frame.device.id, "openclaw-ios", "ui", "operator", scopes.joined(separator: ","),
                "123456789", token.value, "fixture-nonce", "ios", ""
            ].joined(separator: "|")
            let signature = try #require(decodeBase64URL(frame.device.signature))
            #expect(key.publicKey.isValidSignature(signature, for: Data(expected.utf8)))
            #expect(frame.device.id.count == 64)
            #expect(decodeBase64URL(frame.device.publicKey) == key.publicKey.rawRepresentation)
            let request = try GatewayRequest.encode(id: "fixture-connect", method: .connect, params: frame)
            let wire = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
            let params = try #require(wire["params"] as? [String: Any])
            #expect(params["scopes"] as? [String] == scopes)
            let auth = try #require(params["auth"] as? [String: String])
            #expect(auth.count == 1)
            switch token {
            case .bootstrap: #expect(auth["token"] == token.value)
            case .device: #expect(auth["deviceToken"] == token.value)
            }
        }
        let params = ["content": "base64/+/example"]
        let request = try GatewayRequest.encode(id: "fixture", method: .chatSend, params: params)
        #expect(String(bytes: request, encoding: .utf8)?.contains("base64/+/example") == true)
    }

    @Test(.timeLimit(.minutes(1))) func reconnectUsesRotatedTokenAndFailsPendingRPC() async throws {
        let credentials = TestCredentials()
        let first = TestSocket()
        let second = TestSocket()
        let sockets = Mutex([first, second])
        let client = GatewayClient(credentials: credentials) { _ in
            sockets.withLock { $0.isEmpty ? TestSocket() : $0.removeFirst() }
        }
        let endpoint = try GatewayEndpoint("wss://example.com")
        var updates = await client.updates().makeAsyncIterator()
        var sent = first.requests.makeAsyncIterator()
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        first.challenge()
        let request = try await #require(sent.next())
        #expect(request.params?.auth?.token == "REDACTED_TEST_TOKEN")
        first.hello(id: request.id, token: "REDACTED_FIRST_TOKEN")
        try await waitFor(.connected, updates: &updates)
        first.event("tick", sequence: 10)
        first.event("unrelated", sequence: 13)
        first.emit(
            """
            {"type":"event","event":"chat","seq":18,
             "payload":{"sessionKey":"s1","runId":"r1","seq":7,"state":"delta","deltaText":"hello"}}
            """
        )
        var sawChat = false
        while let update = await updates.next() {
            if case .chat(let event) = update.update, event.seq == 7, event.deltaText == "hello" {
                sawChat = true
                break
            }
        }
        #expect(sawChat)

        let pending = Task { try await client.listSessions() }
        let list = try await #require(sent.next())
        #expect(list.method == "sessions.list")
        await client.retry()
        await #expect(throws: GatewayError.disconnected) { try await pending.value }

        var retried = second.requests.makeAsyncIterator()
        second.challenge()
        let connect = try await #require(retried.next())
        #expect(connect.params?.auth?.deviceToken == "REDACTED_FIRST_TOKEN")
        #expect(connect.params?.auth?.token == nil)
        second.hello(id: connect.id, token: "REDACTED_ROTATED_TOKEN")
        try await waitFor(.connected, updates: &updates)
        let account = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        #expect(credentials.read(account) == Data("REDACTED_ROTATED_TOKEN".utf8))
        try await client.forget(endpoint)
        #expect(credentials.read(account) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func pairingChallengeCanBeRetriedManually() async throws {
        let first = TestSocket()
        let second = TestSocket()
        let sockets = Mutex([first, second])
        let client = GatewayClient(credentials: TestCredentials()) { _ in
            sockets.withLock { $0.isEmpty ? TestSocket() : $0.removeFirst() }
        }
        let endpoint = try GatewayEndpoint("wss://example.com")
        var updates = await client.updates().makeAsyncIterator()
        var sent = first.requests.makeAsyncIterator()
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        first.challenge()
        let request = try await #require(sent.next())
        first.emit(
            """
            {"type":"res","id":"\(request.id)","ok":false,
             "error":{"code":"NOT_PAIRED","details":{"code":"PAIRING_REQUIRED"}}}
            """
        )
        try await waitFor(.pairingPending, updates: &updates)
        await client.foreground()
        var snapshot = await client.updates().makeAsyncIterator()
        let observed = try await #require(snapshot.next())
        guard case .connection(.pairingPending, _) = observed.update else {
            Issue.record("Expected pairingPending after foreground, got \(observed.update)")
            return
        }
        #expect(sockets.withLock { $0.count } == 1)
        await client.retry()
        var retry = second.requests.makeAsyncIterator()
        second.challenge()
        let connect = try await #require(retry.next())
        #expect(connect.params?.auth?.token == "REDACTED_TEST_TOKEN")
        second.hello(id: connect.id, token: "REDACTED_FIRST_TOKEN")
        try await waitFor(.connected, updates: &updates)
        try await client.forget(endpoint)
    }

    @Test(.timeLimit(.minutes(1))) func connectWithoutTokenClearsRejectedBootstrapToken() async throws {
        let credentials = TestCredentials()
        let endpoint = try GatewayEndpoint("wss://example.com")
        let account = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        credentials.save(Data("REDACTED_SAVED_TOKEN".utf8), account: account)
        let first = TestSocket()
        let second = TestSocket()
        let sockets = Mutex([first, second])
        let client = GatewayClient(credentials: credentials) { _ in
            sockets.withLock { $0.isEmpty ? TestSocket() : $0.removeFirst() }
        }
        var updates = await client.updates().makeAsyncIterator()
        var firstRequests = first.requests.makeAsyncIterator()
        await client.connect(to: endpoint, token: "REDACTED_BAD_TOKEN")
        first.challenge()
        let rejected = try await #require(firstRequests.next())
        #expect(rejected.params?.auth?.token == "REDACTED_BAD_TOKEN")
        first.emit(
            """
            {"type":"res","id":"\(rejected.id)","ok":false,"error":{"code":"AUTH_INVALID"}}
            """
        )
        try await waitFor(.failed(GatewayError.authentication.localizedDescription), updates: &updates)

        var secondRequests = second.requests.makeAsyncIterator()
        await client.connect(to: endpoint, token: nil)
        second.challenge()
        let fallback = try await #require(secondRequests.next())
        #expect(fallback.params?.auth?.token == nil)
        #expect(fallback.params?.auth?.deviceToken == "REDACTED_SAVED_TOKEN")
        try await client.forget(endpoint)
    }

    @Test(.timeLimit(.minutes(1))) func invalidHelloPolicyDoesNotPersistDeviceToken() async throws {
        let credentials = TestCredentials()
        let endpoint = try GatewayEndpoint("wss://example.com")
        let account = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        credentials.save(Data("REDACTED_EXISTING_TOKEN".utf8), account: account)
        let socket = TestSocket()
        let client = GatewayClient(credentials: credentials) { _ in socket }
        var updates = await client.updates().makeAsyncIterator()
        var requests = socket.requests.makeAsyncIterator()
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        socket.challenge()
        let connect = try await #require(requests.next())
        socket.emit(
            """
            {"type":"res","id":"\(connect.id)","ok":true,"payload":{"type":"hello-ok","protocol":4,
            "auth":{"deviceToken":"REDACTED_BAD_POLICY_TOKEN"},
            "policy":{"maxPayload":0,"maxBufferedBytes":33554432,"tickIntervalMs":30000}}}
            """
        )
        try await waitFor(.failed(GatewayError.invalidResponse.localizedDescription), updates: &updates)
        #expect(credentials.read(account) == Data("REDACTED_EXISTING_TOKEN".utf8))
        try await client.forget(endpoint)
    }

    @Test(.timeLimit(.minutes(1))) func unsupportedProtocolHelloWithoutPolicyFailsTerminally() async throws {
        let endpoint = try GatewayEndpoint("wss://example.com")
        let socket = TestSocket()
        let client = GatewayClient(credentials: TestCredentials()) { _ in socket }
        var updates = await client.updates().makeAsyncIterator()
        var requests = socket.requests.makeAsyncIterator()
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        socket.challenge()
        let connect = try await #require(requests.next())
        socket.emit(
            """
            {"type":"res","id":"\(connect.id)","ok":true,"payload":{"type":"hello-ok","protocol":3}}
            """
        )
        try await waitFor(.failed(GatewayError.unsupportedProtocol.localizedDescription), updates: &updates)
        try await client.forget(endpoint)
    }

    @Test(.timeLimit(.minutes(1))) func protocolFourHelloMissingPolicyFailsTerminally() async throws {
        let endpoint = try GatewayEndpoint("wss://example.com")
        let socket = TestSocket()
        let client = GatewayClient(credentials: TestCredentials()) { _ in socket }
        var updates = await client.updates().makeAsyncIterator()
        var requests = socket.requests.makeAsyncIterator()
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        socket.challenge()
        let connect = try await #require(requests.next())
        socket.emit(
            """
            {"type":"res","id":"\(connect.id)","ok":true,"payload":{"type":"hello-ok","protocol":4}}
            """
        )
        try await waitFor(.failed(GatewayError.invalidResponse.localizedDescription), updates: &updates)
        try await client.forget(endpoint)
    }

    @Test func startupSidecarsUnavailableMapsToRetryableStartingUp() throws {
        let startup = try JSONDecoder().decode(
            ResponseError.self,
            from: Data(#"{"code":"UNAVAILABLE","details":{"reason":"startup-sidecars"}}"#.utf8)
        )
        #expect(startup.gatewayError == .startingUp)
        #expect(startup.gatewayError.connectionCanRetry == true)

        let genericUnavailable = try JSONDecoder().decode(
            ResponseError.self, from: Data(#"{"code":"UNAVAILABLE"}"#.utf8)
        )
        #expect(genericUnavailable.gatewayError == .rejected)
        #expect(genericUnavailable.gatewayError.connectionCanRetry == false)

        let authPrecedence = try JSONDecoder().decode(
            ResponseError.self,
            from: Data(
                #"{"code":"UNAVAILABLE","details":{"code":"AUTH_INVALID","reason":"startup-sidecars"}}"#.utf8)
        )
        #expect(authPrecedence.gatewayError == .authentication)
        #expect(authPrecedence.gatewayError.connectionCanRetry == false)
    }

    @Test func mediaURLPreservesPercentEncodedBasePath() throws {
        let endpoint = try GatewayEndpoint("wss://example.com/team%2Fblue/")
        let url = try GatewayMedia.imageURL(
            source: "media://inbound/img.jpg", sessionKey: "session-1", messageID: "msg-1", endpoint: endpoint)
        #expect(url.absoluteString.hasPrefix("https://example.com/team%2Fblue/__openclaw__/assistant-media?"))
    }

    @Test(.timeLimit(.minutes(1))) func sessionAbortDecodesSessionAbortStatus() async throws {
        let socket = TestSocket()
        let client = GatewayClient(credentials: TestCredentials()) { _ in socket }
        let endpoint = try GatewayEndpoint("wss://example.com")
        var updates = await client.updates().makeAsyncIterator()
        var requests = socket.requests.makeAsyncIterator()
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        socket.challenge()
        let connect = try await #require(requests.next())
        socket.hello(id: connect.id, token: "REDACTED_DEVICE_TOKEN")
        try await waitFor(.connected, updates: &updates)

        let abortedTask = Task { try await client.abort(session: "s1", runID: "r1", sessionScoped: true) }
        let abortedRequest = try await #require(requests.next())
        #expect(abortedRequest.method == "sessions.abort")
        socket.emit(
            #"{"type":"res","id":"\#(abortedRequest.id)","ok":true,"payload":{"status":"aborted"}}"#
        )
        #expect(try await abortedTask.value.aborted == true)

        let idleTask = Task { try await client.abort(session: "s1", runID: "r1", sessionScoped: true) }
        let idleRequest = try await #require(requests.next())
        #expect(idleRequest.method == "sessions.abort")
        socket.emit(
            #"{"type":"res","id":"\#(idleRequest.id)","ok":true,"payload":{"status":"no-active-run"}}"#
        )
        #expect(try await idleTask.value.aborted == false)
        try await client.forget(endpoint)
    }

    private func decodeBase64URL(_ value: String) -> Data? {
        let ordinary = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - ordinary.count % 4) % 4)
        return Data(base64Encoded: ordinary + padding)
    }

    private func waitFor(
        _ expected: ConnectionState, updates: inout AsyncStream<GatewayObservation>.Iterator
    ) async throws {
        while let update = await updates.next() {
            if case .connection(let state, _) = update.update, state == expected { return }
        }
        throw GatewayError.disconnected
    }
}

final class TestCredentials: CredentialStore {
    private let items = Mutex<[String: Data]>([:])

    func prepareInstall() {}
    func read(_ account: String) -> Data? { items.withLock { $0[account] } }
    func save(_ data: Data, account: String) { items.withLock { $0[account] = data } }
    func remove(_ account: String) { items.withLock { $0[account] = nil } }
}

private struct RecordedRequest: Decodable, Sendable {
    struct Auth: Decodable, Sendable {
        let token: String?
        let deviceToken: String?
    }
    struct Parameters: Decodable, Sendable { let auth: Auth? }
    let id: String
    let method: String
    let params: Parameters?
}

private final class TestSocket: WebSocketTransport {
    private let messages = AsyncThrowingStream<Data, any Error>.makeStream()
    private let sent = AsyncStream<RecordedRequest>.makeStream()
    var requests: AsyncStream<RecordedRequest> { sent.stream }

    func open() {}
    func close() {
        messages.continuation.finish(throwing: GatewayError.disconnected)
        sent.continuation.finish()
    }

    func send(_ data: Data) async throws {
        sent.continuation.yield(try JSONDecoder().decode(RecordedRequest.self, from: data))
    }

    func receive() async throws -> Data {
        var iterator = messages.stream.makeAsyncIterator()
        guard let next = try await iterator.next() else { throw GatewayError.disconnected }
        return next
    }

    func ping() async throws {}
    func setReceiveLimit(_ bytes: Int) {}

    func emit(_ json: String) { messages.continuation.yield(Data(json.utf8)) }

    func challenge() {
        emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"fixture-nonce","ts":123456789}}"#)
    }

    func event(_ name: String, sequence: Int) {
        emit(#"{"type":"event","event":"\#(name)","seq":\#(sequence)}"#)
    }

    func hello(id: String, token: String) {
        emit(
            """
            {"type":"res","id":"\(id)","ok":true,"payload":{"type":"hello-ok","protocol":4,
            "auth":{"deviceToken":"\(token)"},"policy":{"maxPayload":10485760,"maxBufferedBytes":33554432,
            "tickIntervalMs":30000}}}
            """
        )
    }
}
