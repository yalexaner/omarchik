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
        #expect(throws: GatewayError.invalidEndpoint) { try GatewayEndpoint("ws://example.com") }
        #expect(throws: GatewayError.invalidEndpoint) { try GatewayEndpoint("wss://secret@example.com") }
    }

    @Test func handshakeSignsExactlyTheTokenSentWithNativeMetadata() throws {
        let challenge = try JSONDecoder().decode(
            ConnectChallenge.self, from: Data(#"{"nonce":"fixture-nonce","ts":123456789}"#.utf8))
        let key = Curve25519.Signing.PrivateKey()
        let credentials: [AuthToken] = [.bootstrap("REDACTED_TEST_TOKEN"), .device("REDACTED_DEVICE_TOKEN")]
        for token in credentials {
            let frame = try DeviceIdentity.connect(challenge: challenge, token: token, key: key, version: "1.0")
            let expected = [
                "v3", frame.device.id, "openclaw-ios", "ui", "operator", "operator.read,operator.write",
                "123456789", token.value, "fixture-nonce", "ios", ""
            ].joined(separator: "|")
            let signature = try #require(decodeBase64URL(frame.device.signature))
            #expect(key.publicKey.isValidSignature(signature, for: Data(expected.utf8)))
            #expect(frame.device.id.count == 64)
            #expect(decodeBase64URL(frame.device.publicKey) == key.publicKey.rawRepresentation)
            let auth = try #require(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(token)) as? [String: String])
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
        var sawGap = false
        while let update = await updates.next() {
            if case .sequenceGap = update.update {
                sawGap = true
                break
            }
        }
        #expect(sawGap)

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
