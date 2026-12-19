import Foundation
import Synchronization
import Testing

@testable import Omarchik

@MainActor
struct CredentialPurgeLifecycleTests {
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func foregroundDuringCrossOriginPurgeResumesOnlyTheEligibleOrigin(failPurge: Bool) async throws {
        let old = try GatewayEndpoint("wss://old.example.com")
        let next = try GatewayEndpoint("wss://new.example.com")
        let initial = ProbeSocket()
        let resumed = ProbeSocket()
        let origins = Mutex<[String]>([])
        let gateway = GatewayClient(credentials: TestCredentials()) { url in
            origins.withLock {
                $0.append(url.absoluteString)
                return $0.count == 1 ? initial : resumed
            }
        }
        let namespace = "omarchik-purge-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: namespace))
        let root = FileManager.default.temporaryDirectory.appending(path: namespace)
        let cache = OfflineChatCache(root: root)
        let entered = LatchedGate()
        let unblock = LatchedGate()
        defaults.set(old.url.absoluteString, forKey: "gateway.url")
        let store = ChatStore(
            gateway: gateway, diagnostics: SilentDiagnostics(), cache: cache,
            purgeCache: {
                entered.release()
                try await unblock.wait()
                if failPurge { throw CocoaError(.fileWriteNoPermission) }
                try await cache.forget($0)
            }, defaults: defaults)
        defer {
            await gateway.stop()
            unblock.release()
            initial.close()
            resumed.close()
            defaults.removePersistentDomain(forName: namespace)
            try? FileManager.default.removeItem(at: root)
        }

        let credentials = "REDACTED_INITIAL_TOKEN"
        await gateway.connect(to: old, token: credentials)
        try await completeHandshake(initial)
        await store.sceneChanged(isActive: false).value

        let install = Task { try await store.connect(address: next.url.absoluteString, token: "REDACTED_TEST_TOKEN") }
        defer { install.cancel() }
        try await entered.wait()
        await store.sceneChanged(isActive: true).value
        #expect(await gateway.link == nil)
        #expect(origins.withLock { $0 } == [old.url.absoluteString])
        unblock.release()

        try await checkResult(install, expected: failPurge ? old : next, failPurge: failPurge, store: store)
        try await completeHandshake(resumed)
        let eligible = failPurge ? old : next
        #expect(origins.withLock { $0 } == [old.url.absoluteString, eligible.url.absoluteString])
    }

    @Test(.timeLimit(.minutes(1))) func failedPurgeKeepsObservingPongAndIncognitoFlags() async throws {
        let origin = try GatewayEndpoint("wss://old.example.com")
        let credentials = TestCredentials()
        credentials.save(Data("REDACTED_TEST_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: origin.origin))
        let socket = ProbeSocket(pingMode: .manual)
        let gateway = GatewayClient(credentials: credentials, probeFreshnessWindow: .zero) { _ in socket }
        let namespace = "omarchik-observing-purge-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: namespace))
        defaults.set(origin.url.absoluteString, forKey: "gateway.url")
        let root = FileManager.default.temporaryDirectory.appending(path: namespace)
        let cache = OfflineChatCache(root: root)
        let entered = LatchedGate()
        let release = LatchedGate()
        let store = ChatStore(
            gateway: gateway, diagnostics: SilentDiagnostics(), cache: cache,
            purgeCache: { _ in
                entered.release()
                try await release.wait()
                throw CocoaError(.fileWriteNoPermission)
            }, defaults: defaults)
        let observer = Task { await store.start() }
        defer {
            observer.cancel()
            await gateway.stop()
            release.release()
            socket.close()
            socket.drainPings()
            defaults.removePersistentDomain(forName: namespace)
            try? FileManager.default.removeItem(at: root)
        }
        try await completeHandshake(socket)
        let sessions = try await socket.nextRequest(method: "sessions.list")
        try await verifyFailedPurge(store, socket: socket, sessions: sessions, entered: entered, release: release)
    }

    private func verifyFailedPurge(
        _ store: ChatStore, socket: ProbeSocket, sessions: HarnessRequest, entered: LatchedGate, release: LatchedGate
    ) async throws {
        let context = try #require(store.cacheContext)
        let snapshot = CachedTranscript(messages: [], deltaCursor: "fixture", olderPage: nil)
        await store.cache.storeTranscript(snapshot, for: "private", in: context)
        await store.sceneChanged(isActive: true).value
        try await socket.waitForPing(count: 1)
        try await waitUntil { store.isProbing }
        let install = Task { try await store.connect(address: "wss://new.example.com", token: "REDACTED_TEST_TOKEN") }
        defer { install.cancel() }
        try await entered.wait()
        socket.resolvePing()
        try await waitUntil { !store.isProbing }
        socket.replyJSON(id: sessions.id, payload: #"{"sessions":[{"key":"private","incognito":true}]}"#)
        try await waitUntil { !store.loadingSessions }
        #expect(store.incognitoKeys.contains("private"))
        #expect(await store.cache.transcript(for: "private", in: context) == nil)
        release.release()
        await #expect(throws: CocoaError.self) { try await install.value }
        #expect(store.connectionState == .connected)
        #expect(!store.isProbing && !socket.isClosed)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func failedSameOriginPurgeRestoresThePreviousDestination(suspend: Bool) async throws {
        let old = try GatewayEndpoint("wss://example.com/previous")
        let first = ProbeSocket()
        let resumed = ProbeSocket()
        let origins = Mutex<[URL]>([])
        let gateway = GatewayClient(credentials: TestCredentials()) { url in
            origins.withLock {
                $0.append(url)
                return $0.count == 1 ? first : resumed
            }
        }
        let namespace = "omarchik-same-origin-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: namespace))
        defaults.set(old.url.absoluteString, forKey: "gateway.url")
        let entered = LatchedGate()
        let release = LatchedGate()
        let store = ChatStore(
            gateway: gateway, diagnostics: SilentDiagnostics(),
            purgeCache: { _ in
                entered.release()
                try await release.wait()
                throw CocoaError(.fileWriteNoPermission)
            }, defaults: defaults)
        defer {
            await gateway.stop()
            release.release()
            first.close()
            resumed.close()
            defaults.removePersistentDomain(forName: namespace)
        }
        await gateway.connect(to: old, token: "REDACTED_INITIAL_TOKEN")
        try await completeHandshake(first)
        let install = Task {
            try await store.connect(address: "wss://example.com/replacement", token: "REDACTED_TEST_TOKEN")
        }
        defer { install.cancel() }
        try await entered.wait()
        #expect(first.isClosed)
        await store.sceneChanged(isActive: !suspend).value
        #expect(origins.withLock { $0 } == [old.url])
        release.release()
        await #expect(throws: CocoaError.self) { try await install.value }
        if suspend {
            #expect(!resumed.isOpened)
            await store.sceneChanged(isActive: true).value
        }
        try await completeHandshake(resumed)
        #expect(store.endpoint == old)
        #expect(origins.withLock { $0 } == [old.url, old.url])
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["AUTH_TOKEN_MISMATCH", "PAIRING_REQUIRED"])
    func failedSameOriginPurgeRestoresSuppressedTerminalState(code: String) async throws {
        let endpoint = try GatewayEndpoint("wss://example.com/previous")
        let first = ProbeSocket()
        let revived = ProbeSocket()
        let pool = Mutex([first, revived])
        let gateway = GatewayClient(credentials: TestCredentials()) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        let namespace = "omarchik-terminal-purge-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: namespace))
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let entered = LatchedGate()
        let release = LatchedGate()
        let store = ChatStore(
            gateway: gateway, diagnostics: SilentDiagnostics(),
            purgeCache: { _ in
                entered.release()
                try await release.wait()
                throw CocoaError(.fileWriteNoPermission)
            }, defaults: defaults)
        defer {
            await gateway.stop()
            release.release()
            first.close()
            revived.close()
            defaults.removePersistentDomain(forName: namespace)
        }

        let terminal = try await rejectHandshake(code: code, on: first, gateway: gateway, endpoint: endpoint)
        store.setConnectionState(.connecting, policy: .fallback)
        store.setProbing(true)
        let install = Task {
            try await store.connect(address: "wss://example.com/replacement", token: "REDACTED_TEST_TOKEN")
        }
        defer { install.cancel() }
        try await entered.wait()
        store.handleObservation(terminal)
        #expect(store.connectionState == .connecting)
        release.release()
        await #expect(throws: CocoaError.self) { try await install.value }
        let actualState = await gateway.state
        #expect(store.connectionState == actualState)
        #expect(!store.isProbing)
        await store.sceneChanged(isActive: false).value
        await store.sceneChanged(isActive: true).value
        #expect(await gateway.link == nil)
        #expect(!revived.isOpened)
    }

    private func rejectHandshake(
        code: String, on socket: ProbeSocket, gateway: GatewayClient, endpoint: GatewayEndpoint
    ) async throws -> GatewayObservation {
        var updates = await gateway.updates().makeAsyncIterator()
        await gateway.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":123}}"#)
        let request = try await socket.nextRequest(method: "connect")
        socket.emit(#"{"type":"res","id":"\#(request.id)","ok":false,"error":{"code":"\#(code)"}}"#)
        while let observation = await updates.next() {
            switch observation.update {
            case .connection(.failed, _), .connection(.pairingPending, _): return observation
            default: continue
            }
        }
        throw GatewayError.disconnected
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func checkResult(
        _ install: Task<Void, any Error>, expected: GatewayEndpoint, failPurge: Bool, store: ChatStore
    ) async throws {
        if failPurge {
            await #expect(throws: CocoaError.self) { try await install.value }
        } else {
            try await install.value
        }
        #expect(store.endpoint == expected)
    }

    private func completeHandshake(_ socket: ProbeSocket) async throws {
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":123}}"#)
        let request = try await socket.nextRequest(method: "connect")
        socket.replyJSON(
            id: request.id,
            payload: """
                {"type":"hello-ok","protocol":4,"auth":{"deviceToken":"REDACTED_TEST_TOKEN"},
                "policy":{"maxPayload":10485760,"maxBufferedBytes":33554432,"tickIntervalMs":30000}}
                """)
    }
}
