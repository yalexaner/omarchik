import Foundation
import Synchronization
import Testing

@testable import Omarchik

struct GatewayLinkLifecycleTests {
    @Test func duplicatePongOnlyCompletesOnce() async throws {
        try await URLSessionWebSocketTransport.awaitPong { callback in
            callback(nil)
            callback(GatewayError.disconnected)
        }
    }

    @Test(.timeLimit(.minutes(1))) func cancellationCompletesWhenPongNeverArrives() async throws {
        let captured = Mutex<(@Sendable ((any Error)?) -> Void)?>(nil)
        let task = Task {
            try await URLSessionWebSocketTransport.awaitPong { callback in
                captured.withLock { $0 = callback }
            }
        }
        try await waitUntil { captured.withLock { $0 != nil } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let callback = captured.withLock { $0 }
        callback?(nil)
    }

    @Test(.timeLimit(.minutes(1))) func keepaliveSharesProbeAndIgnoresFailureAfterInboundFrame() async throws {
        let socket = ProbeSocket(pingMode: .manual)
        let client = GatewayClient(
            credentials: TestCredentials(), keepaliveInterval: .milliseconds(50), probeFreshnessWindow: .zero
        ) { _ in socket }
        defer {
            await client.stop()
            socket.drainPings()
        }
        try await connect(client, socket)
        try await socket.waitForPing(count: 1)
        await client.foreground()
        try await waitUntil { await client.pendingPing?.waiters.count == 2 }
        #expect(socket.pingCount == 1)
        socket.emit(#"{"type":"event","event":"tick","seq":5}"#)
        try await waitUntil { await client.activeProbe == nil }
        let generation = await client.currentGeneration
        socket.failPing()
        try await socket.waitForPing(count: 2)
        #expect(await client.currentGeneration == generation)
        #expect(!socket.isClosed)
    }

    @Test(.timeLimit(.minutes(1))) func suspensionFailsRPCAndReconnectsWithPongStillPending() async throws {
        let first = ProbeSocket(pingMode: .manual)
        let second = ProbeSocket()
        let sockets = Mutex([first, second])
        let client = GatewayClient(credentials: TestCredentials(), keepaliveInterval: .milliseconds(50)) { _ in
            sockets.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        defer {
            await client.stop()
            first.drainPings()
            second.close()
        }
        try await connect(client, first)
        try await first.waitForPing(count: 1)
        let oldPing = try #require(await client.pendingPing?.task)
        let request = Task { try await client.listSessions() }
        _ = try await first.nextRequest(method: "sessions.list")
        await client.setSceneActive(false, revision: 1)
        await #expect(throws: GatewayError.disconnected) { try await request.value }
        #expect(first.isClosed)
        #expect(!second.isOpened)
        await client.setSceneActive(true, revision: 2)
        await client.setSceneActive(false, revision: 1)
        try await finishHandshake(second)
        try await waitUntil { await client.state == .connected }
        first.failPing()
        try await waitForCompletion(oldPing)
        #expect(!second.isClosed)
        #expect(await client.state == .connected)
    }

    @Test(.timeLimit(.minutes(1))) func startupAndTerminalFailuresRespectSuspension() async throws {
        let socket = ProbeSocket()
        let count = Mutex(0)
        let client = GatewayClient(credentials: TestCredentials()) { _ in
            count.withLock { $0 += 1 }
            return socket
        }
        defer {
            await client.stop()
            socket.close()
        }
        await client.setSceneActive(false, revision: 1)
        let endpoint = try GatewayEndpoint("wss://example.com")
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        #expect(count.withLock { $0 } == 0)
        await client.setSceneActive(true, revision: 2)
        let request = try await challenge(socket)
        socket.emit(#"{"type":"res","id":"\#(request.id)","ok":false,"error":{"code":"AUTH_TOKEN_MISMATCH"}}"#)
        try await waitUntil {
            if case .failed = await client.state { return true }
            return false
        }
        await client.setSceneActive(false, revision: 3)
        await client.setSceneActive(true, revision: 4)
        #expect(count.withLock { $0 } == 1)
    }

    @Test(.timeLimit(.minutes(1))) func onlyEligibleAttemptConnectsAfterBackgroundDuringServerBackoff() async throws {
        let first = ProbeSocket()
        let second = ProbeSocket()
        let pool = Mutex([first, second])
        let client = GatewayClient(credentials: TestCredentials()) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        defer {
            await client.stop()
            first.close()
            second.close()
        }
        let endpoint = try GatewayEndpoint("wss://example.com")
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        let request = try await challenge(first)
        first.emit(
            #"{"type":"res","id":"\#(request.id)","ok":false,"error":{"code":"AUTH_RATE_LIMITED","retryAfterMs":1500}}"#
        )
        try await waitUntil { await client.rateLimitedUntil != nil }
        let deadline = try #require(await client.rateLimitedUntil)
        await client.setSceneActive(false, revision: 1)
        await client.setSceneActive(true, revision: 2)
        await client.setSceneActive(false, revision: 3)
        await client.setSceneActive(true, revision: 4)
        #expect(await client.rateLimitedUntil == deadline)
        #expect(!second.isOpened)
        try await waitUntil { second.isOpened }
        #expect(ContinuousClock.now >= deadline)
        try await finishHandshake(second)
        try await waitUntil { await client.state == .connected }
    }

    @Test(.timeLimit(.minutes(1))) func foregroundDuringCredentialReplacementCannotReviveOldAttempt() async throws {
        let first = ProbeSocket()
        let second = ProbeSocket()
        let pool = Mutex([first, second])
        let client = GatewayClient(credentials: TestCredentials()) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        defer {
            await client.stop()
            first.close()
            second.close()
        }
        let endpoint = try GatewayEndpoint("wss://example.com")
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        _ = try await challenge(first)
        // Suspend while the first socket is still waiting for hello.
        await client.setSceneActive(false, revision: 1)
        #expect(first.isClosed)
        #expect(!second.isOpened)
        // The store does this before cache I/O and installing replacement credentials.
        await client.clearConnection()
        await client.setSceneActive(true, revision: 2)
        #expect(await client.link == nil)
        #expect(await client.state == .disconnected)
        #expect(!second.isOpened)

        await client.connect(to: endpoint, token: "REDACTED_REPLACEMENT_TOKEN")
        try await finishHandshake(second)
        try await waitUntil { await client.state == .connected }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["AUTH_TOKEN_MISMATCH", "AUTH_SCOPE_MISMATCH"])
    func sceneChangesDoNotReviveRejectionWhileRecorderIsPending(code: String) async throws {
        let socket = ProbeSocket()
        let created = Mutex(0)
        let credentials = TestCredentials()
        let endpoint = try GatewayEndpoint("wss://example.com")
        credentials.save(
            Data("REDACTED_TEST_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: endpoint.origin))
        let client = GatewayClient(credentials: credentials) { _ in
            created.withLock { $0 += 1 }
            return socket
        }
        let entered = LatchedGate()
        let release = LatchedGate()
        await client.setAuthRejectionRecorder { _, _, _ in
            entered.release()
            // The real recorder can finish after the receive task has been cancelled.
            await Task.detached { try? await release.wait() }.value
        }
        defer {
            await client.stop()
            release.release()
            socket.close()
        }
        var observations = await client.updates().makeAsyncIterator()
        await client.connect(to: endpoint)
        let request = try await challenge(socket)
        socket.emit(#"{"type":"res","id":"\#(request.id)","ok":false,"error":{"code":"\#(code)"}}"#)
        try await entered.wait()
        await client.setSceneActive(false, revision: 1)
        await client.setSceneActive(true, revision: 2)
        #expect(await client.hasTerminalConnectionState)
        if code == "AUTH_SCOPE_MISMATCH" {
            #expect(await client.state == .scopeUpgradeRequired)
        }
        #expect(created.withLock { $0 } == 1)
        release.release()

        while let observation = await observations.next() {
            if case .authRejected = observation.update { break }
        }
        #expect(await client.authenticationRejectionID == nil)
        #expect(created.withLock { $0 } == 1)
    }

    @Test(.timeLimit(.minutes(1))) func retryDeadlineSurvivesSceneChangesBeforeRunnerUnwinds() async throws {
        let first = ProbeSocket()
        let second = ProbeSocket()
        let pool = Mutex([first, second])
        let client = GatewayClient(credentials: TestCredentials()) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        defer {
            await client.stop()
            first.close()
            second.close()
        }
        let endpoint = try GatewayEndpoint("wss://example.com")
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        _ = try await challenge(first)
        let link = try #require(await client.link)
        let response = Data(#"{"ok":false,"error":{"code":"AUTH_RATE_LIMITED","retryAfterMs":1500}}"#.utf8)
        // Drive the real response handler while the runner is still waiting for its next frame.
        await #expect(throws: GatewayError.rateLimited) {
            _ = try await client.decodeHandshakeHello(
                response, decoder: JSONDecoder(), running: link, credentialKind: .bootstrap
            )
        }
        let deadline = try #require(await client.rateLimitedUntil)
        #expect(!first.isClosed)
        await client.setSceneActive(false, revision: 1)
        await client.setSceneActive(true, revision: 2)
        #expect(await client.rateLimitedUntil == deadline)
        #expect(!second.isOpened)
        try await waitUntil { second.isOpened }
        #expect(ContinuousClock.now >= deadline)
    }

    @Test(.timeLimit(.minutes(1))) func olderKeepaliveFrameCannotSatisfyNewForegroundProbe() async throws {
        let first = ProbeSocket(pingMode: .manual)
        let next = ProbeSocket()
        let pool = Mutex([first, next])
        let client = GatewayClient(credentials: TestCredentials(), probeFreshnessWindow: .zero) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        defer {
            await client.stop()
            first.drainPings()
            next.close()
        }
        try await connect(client, first)
        let link = try #require(await client.link)
        let keepalive = Task { try await client.ping(link) }
        defer { keepalive.cancel() }
        try await first.waitForPing(count: 1)
        first.emit(#"{"type":"event","event":"tick","seq":5}"#)
        try await waitUntil { await client.currentLinkLastFrame != link.lastFrame }
        await client.foreground()
        try await waitUntil { await client.pendingPing?.waiters.count == 2 }
        first.failPing()
        try await keepalive.value
        try await waitUntil { next.isOpened }
        #expect(first.isClosed)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func backgroundPausesReconnectGraceAndPreservesSceneState() async throws {
        let (first, second) = (ProbeSocket(), ProbeSocket())
        let pool = Mutex([first, second])
        let gate = LatchedGate()
        let sleepCount = Mutex(0)
        let suite = "omarchik.grace.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let cacheRoot = FileManager.default.temporaryDirectory.appending(path: "omarchik-grace-\(UUID().uuidString)")
        let endpoint = try GatewayEndpoint("wss://example.com")
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let creds = TestCredentials()
        creds.save(Data("REDACTED_TEST_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: endpoint.origin))
        let client = GatewayClient(credentials: creds) { _ in
            pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() }
        }
        let store = ChatStore(
            gateway: client, diagnostics: SilentDiagnostics(), cache: OfflineChatCache(root: cacheRoot),
            defaults: defaults, reconnectGraceDuration: .seconds(5),
            graceSleeper: { _ in
                sleepCount.withLock { $0 += 1 }
                try await gate.wait()
            }
        )
        let runner = Task { await store.start() }
        defer {
            runner.cancel()
            await runner.value
            await client.stop()
            gate.release()
            for socket in [first, second] { socket.close() }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
        }
        try await finishHandshake(first)
        try await waitMain { store.connectionState == .connected }
        await store.sceneChanged(isActive: false).value
        try await waitMain { store.connectionState == .connecting }
        #expect(!store.isSceneActive && store.reconnectGraceActive && store.graceTask == nil)
        #expect(sleepCount.withLock { $0 } == 0)
        await store.sceneChanged(isActive: true).value
        try await waitMain { sleepCount.withLock { $0 } == 1 }
        #expect(store.isSceneActive && store.reconnectGraceActive && store.graceTask != nil)
        gate.release()
        try await waitMain { !store.reconnectGraceActive }
        #expect(store.connectionBannerState == .offline("Connecting"))
        await store.sceneChanged(isActive: false).value
        #expect(!store.isSceneActive && !store.reconnectGraceActive && store.graceTask == nil)
        store.resetChats()
        #expect(!store.isSceneActive)
        await store.sceneChanged(isActive: true).value
        #expect(store.isSceneActive && !store.reconnectGraceActive)
    }

    private func waitForCompletion(_ task: Task<Void, Never>) async throws {
        let (completion, signal) = AsyncStream<Void>.makeStream()
        let relay = Task {
            await task.value
            signal.yield(())
            signal.finish()
        }
        defer {
            relay.cancel()
            signal.finish()
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in completion { return }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw GatewayError.timedOut
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func connect(_ client: GatewayClient, _ socket: ProbeSocket) async throws {
        let endpoint = try GatewayEndpoint("wss://example.com")
        await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
        try await finishHandshake(socket)
        try await waitUntil { await client.state == .connected }
    }

    private func finishHandshake(_ socket: ProbeSocket) async throws {
        let request = try await challenge(socket)
        socket.replyJSON(
            id: request.id,
            payload: """
                {"type":"hello-ok","protocol":4,"auth":{"deviceToken":"REDACTED_TEST_TOKEN"},
                "policy":{"maxPayload":10485760,"maxBufferedBytes":33554432,"tickIntervalMs":30000}}
                """
        )
    }

    private func challenge(_ socket: ProbeSocket) async throws -> HarnessRequest {
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":123}}"#)
        return try await socket.nextRequest(method: "connect")
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private func waitMain(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
