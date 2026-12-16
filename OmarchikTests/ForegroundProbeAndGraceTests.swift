import Foundation
import Synchronization
import Testing

@testable import Omarchik

@Suite(.serialized)
struct ForegroundProbeAndGraceTests {
    @Test(.timeLimit(.minutes(1))) func freshConnectedLinkSkipsPingAndEmitsForegroundAlive() async throws {
        let socket = ProbeSocket()
        let client = GatewayClient(
            credentials: TestCredentials(), probeFreshnessWindow: .seconds(5), probeTimeout: .milliseconds(200)
        ) { _ in socket }
        try await withClient(client, sockets: [socket]) {
            let endpoint = try GatewayEndpoint("wss://example.com")
            var updates = await client.updates().makeAsyncIterator()
            await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
            try await completeHandshake(on: socket)
            try await waitForState(.connected, updates: &updates)
            await client.foreground()
            var sawAlive = false
            while let obs = await updates.next() {
                if case .foregroundAlive = obs.update {
                    sawAlive = true
                    break
                }
                if case .probing(true) = obs.update {
                    Issue.record("Should not ping fresh link")
                    break
                }
            }
            #expect(sawAlive && socket.pingCount == 0)
            try await client.forget(endpoint)
        }
    }

    @Test(.timeLimit(.minutes(1))) func probeBlocksActorMutatingRPCsAndPongKeepsLastFrameUnchanged() async throws {
        let socket = ProbeSocket(pingMode: .manual)
        let client = GatewayClient(
            credentials: TestCredentials(), probeFreshnessWindow: .milliseconds(20), probeTimeout: .seconds(5)
        ) { _ in socket }
        try await withClient(client, sockets: [socket]) {
            let endpoint = try GatewayEndpoint("wss://example.com")
            var updates = await client.updates().makeAsyncIterator()
            await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
            try await completeHandshake(on: socket)
            try await waitForState(.connected, updates: &updates)
            try await Task.sleep(for: .milliseconds(40))
            await client.foreground()
            try await socket.waitForPing(count: 1)

            let beforeWrites = socket.sentCount
            await #expect(throws: GatewayError.disconnected) {
                try await client.send(OutgoingMessage(id: UUID(), text: "hi", attachments: []), to: "s1")
            }
            await #expect(throws: GatewayError.disconnected) {
                try await client.abort(session: "s1", runID: "r1", sessionScoped: false)
            }
            await #expect(throws: GatewayError.disconnected) {
                try await client.abort(session: "s1", runID: "r1", sessionScoped: true)
            }
            #expect(socket.sentCount == beforeWrites)

            // Resolve pong: must emit foregroundAlive and NOT bump lastFrame, so a second foreground() pings again.
            let frameBeforePong = await client.currentLinkLastFrame
            socket.resolvePing()
            try await waitForAlive(updates: &updates)
            #expect(await client.currentLinkLastFrame == frameBeforePong)
            await client.foreground()
            try await socket.waitForPing(count: 2)
            socket.resolvePing()
            try await waitForAlive(updates: &updates)
            try await client.forget(endpoint)
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func quietLinkCoalescesPingBlocksStoreActionsAndDedupesEpoch() async throws {
        let socket = ProbeSocket(pingMode: .manual)
        try await withProbeStore(
            freshness: .zero, timeout: .seconds(5), makeSocket: { _ in socket },
            onTeardown: {
                socket.drainPings()
                socket.close()
            },
            body: { store in
                try await completeHandshake(on: socket)
                try await waitUntil { store.connectionState == .connected }
                let sessReq = try await socket.nextRequest(method: "sessions.list")
                socket.replyJSON(id: sessReq.id, payload: #"{"sessions":[]}"#)
                try await waitUntil { !store.loadingSessions }

                store.background()
                await store.foreground()
                await store.foreground()
                try await socket.waitForPing(count: 1)
                try await waitUntil { store.isProbing }
                #expect(socket.pingCount == 1)

                await #expect(throws: GatewayError.disconnected) {
                    try await store.send(text: "blocked", images: [], id: UUID(), to: "s1")
                }

                socket.resolvePing()
                try await waitUntil { !store.isProbing }
                let catchUp = try await socket.nextRequest(method: "sessions.list")
                socket.replyJSON(id: catchUp.id, payload: #"{"sessions":[]}"#)
                try await waitUntil { !store.loadingSessions }

                // Repeat foreground in same epoch must NOT trigger a second catch-up.
                let beforeRepeat = socket.sessionsListCount
                let beforeScheduled = store.scheduledSessionsRefreshCount
                store.chats["s-sync"] = Chat(run: StreamingReply(id: "r-sync"))
                await store.foreground()
                try await socket.waitForPing(count: 2)
                try await waitUntil { store.isProbing }
                socket.resolvePing()
                try await waitUntil { !store.isProbing }
                let syncEvt = #"{"sessionKey":"s-sync","runId":"r-sync","seq":1,"state":"delta","deltaText":"ok"}"#
                socket.emit(#"{"type":"event","event":"chat","seq":1,"payload":\#(syncEvt)}"#)
                try await waitUntil { store.chat("s-sync").run?.text == "ok" }
                #expect(
                    socket.sessionsListCount == beforeRepeat && store.scheduledSessionsRefreshCount == beforeScheduled)
            })
    }

    @Test(.timeLimit(.minutes(1))) func probeTimeoutRestartsWithoutHangingOnUncooperativePing() async throws {
        let first = ProbeSocket(pingMode: .manual)
        let second = ProbeSocket()
        let pool = Mutex([first, second])
        let client = GatewayClient(
            credentials: TestCredentials(), probeFreshnessWindow: .milliseconds(10), probeTimeout: .milliseconds(80)
        ) { _ in pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() } }
        try await withClient(client, sockets: [first, second]) {
            let endpoint = try GatewayEndpoint("wss://example.com")
            var updates = await client.updates().makeAsyncIterator()
            await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
            try await completeHandshake(on: first)
            try await waitForState(.connected, updates: &updates)
            try await Task.sleep(for: .milliseconds(30))
            await client.foreground()
            try await first.waitForPing(count: 1)
            try await waitForState(.connecting, updates: &updates)
            try await completeHandshake(on: second)
            try await waitForState(.connected, updates: &updates)
            try await client.forget(endpoint)
        }
    }

    @Test(.timeLimit(.minutes(1))) func inboundFrameSupersedesProbeFailureAndEmitsAlive() async throws {
        let socket = ProbeSocket(pingMode: .manual)
        let client = GatewayClient(
            credentials: TestCredentials(), probeFreshnessWindow: .milliseconds(10), probeTimeout: .seconds(5)
        ) { _ in socket }
        try await withClient(client, sockets: [socket]) {
            let endpoint = try GatewayEndpoint("wss://example.com")
            var updates = await client.updates().makeAsyncIterator()
            await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
            try await completeHandshake(on: socket)
            try await waitForState(.connected, updates: &updates)
            try await Task.sleep(for: .milliseconds(30))
            await client.foreground()
            try await socket.waitForPing(count: 1)
            try await waitForProbing(true, updates: &updates)
            let pingTask = await client.currentProbePingTask
            socket.emit(#"{"type":"event","event":"tick","seq":5}"#)
            var sawProbingFalse = false
            var sawAlive = false
            while let obs = await updates.next() {
                switch obs.update {
                case .probing(false): sawProbingFalse = true
                case .foregroundAlive: sawAlive = true
                default: break
                }
                if sawProbingFalse, sawAlive { break }
            }
            #expect(sawProbingFalse && sawAlive)
            socket.failPing()
            await pingTask?.value
            #expect(socket.isClosed == false)
            try await client.forget(endpoint)
        }
    }

    @Test(.timeLimit(.minutes(1))) func staleProbeAfterEndpointSwitchIsIgnored() async throws {
        let first = ProbeSocket(pingMode: .manual)
        let second = ProbeSocket()
        let pool = Mutex([first, second])
        let client = GatewayClient(
            credentials: TestCredentials(), probeFreshnessWindow: .milliseconds(10), probeTimeout: .seconds(5)
        ) { _ in pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() } }
        try await withClient(client, sockets: [first, second]) {
            let endpoint1 = try GatewayEndpoint("wss://first.example.com")
            let endpoint2 = try GatewayEndpoint("wss://second.example.com")
            var updates = await client.updates().makeAsyncIterator()
            await client.connect(to: endpoint1, token: "REDACTED_TEST_TOKEN")
            try await completeHandshake(on: first)
            try await waitForState(.connected, updates: &updates)
            try await Task.sleep(for: .milliseconds(30))
            await client.foreground()
            try await first.waitForPing(count: 1)
            let pingTask = await client.currentProbePingTask
            await client.connect(to: endpoint2, token: "REDACTED_TEST_TOKEN")
            try await completeHandshake(on: second)
            try await waitForState(.connected, updates: &updates)
            first.failPing()
            await pingTask?.value
            #expect(second.isClosed == false)
            try await client.forget(endpoint2)
        }
    }

    @Test(.timeLimit(.minutes(1))) func connectingRespectsUnchallengedChallengedWindowsAndWakesBackoff() async throws {
        let first = ProbeSocket()
        let second = ProbeSocket()
        let third = ProbeSocket()
        let pool = Mutex([first, second, third])
        let age = Mutex<Duration>(.zero)
        let client = GatewayClient(
            credentials: TestCredentials(), challengeTimeout: .milliseconds(120), handshakeTimeout: .seconds(5),
            makeSocket: { _ in pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() } },
            connectingAge: { _ in age.withLock { $0 } }
        )
        try await withClient(client, sockets: [first, second, third]) {
            let endpoint = try GatewayEndpoint("wss://example.com")
            var updates = await client.updates().makeAsyncIterator()
            await client.connect(to: endpoint, token: "REDACTED_TEST_TOKEN")
            try await waitForState(.connecting, updates: &updates)
            try await waitUntil { first.isOpened }
            let gen1 = await client.currentGeneration
            await client.foreground()
            #expect(await client.currentGeneration == gen1 && !first.isClosed && pool.withLock { $0.count } == 2)
            first.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":123}}"#)
            _ = try await first.nextRequest(method: "connect")
            age.withLock { $0 = .milliseconds(200) }
            await client.foreground()
            #expect(await client.currentGeneration == gen1 && !first.isClosed && pool.withLock { $0.count } == 2)
            age.withLock { $0 = .zero }
            first.close()
            let backoffDeadline = ContinuousClock.now + .seconds(5)
            while await !client.isSleepingBackoff {
                if ContinuousClock.now >= backoffDeadline { throw GatewayError.timedOut }
                try await Task.sleep(for: .milliseconds(5))
            }
            let genBefore = await client.currentGeneration
            await client.foreground()
            #expect(await client.currentGeneration != genBefore)
            try await completeHandshake(on: second)
            try await waitForState(.connected, updates: &updates)
            try await client.forget(endpoint)
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func reconnectGraceAppliesOnlyToPreviouslyConnectedTransientLoss() async throws {
        let first = ProbeSocket()
        let second = ProbeSocket()
        let pool = Mutex([first, second])
        let gate = LatchedGate()
        try await withProbeStore(
            graceDuration: .seconds(5),
            graceSleeper: { _ in try await gate.wait() },
            makeSocket: { _ in pool.withLock { $0.isEmpty ? ProbeSocket() : $0.removeFirst() } },
            onTeardown: {
                gate.release()
                for socket in [first, second] { socket.close() }
            },
            body: { store in
                try await waitUntil { store.connectionState == .connecting }
                #expect(store.reconnectGraceActive == false)
                #expect(store.connectionBannerState == .offline("Connecting"))

                try await completeHandshake(on: first)
                try await waitUntil { store.connectionState == .connected }
                #expect(store.connectionBannerState == .hidden)

                first.close()
                try await waitUntil { store.connectionState == .connecting }
                #expect(store.reconnectGraceActive == true)
                #expect(store.connectionBannerState == .reconnecting)

                gate.release()
                try await waitUntil { !store.reconnectGraceActive }
                #expect(store.connectionBannerState == .offline("Connecting"))

                // Background reconnect must not consume foreground catch-up for the upcoming foreground().
                store.background()
                try await completeHandshake(on: second)
                try await waitUntil { store.connectionState == .connected }
                let bgReq = try await second.nextRequest(method: "sessions.list")
                second.replyJSON(id: bgReq.id, payload: #"{"sessions":[]}"#)
                try await waitUntil { !store.loadingSessions }
                let beforeFg = second.sessionsListCount
                await store.foreground()
                let fgReq = try await second.nextRequest(method: "sessions.list")
                second.replyJSON(id: fgReq.id, payload: #"{"sessions":[]}"#)
                try await waitUntil { second.sessionsListCount == beforeFg + 1 }
            })
    }

    @MainActor
    private func withProbeStore(
        freshness: Duration = .seconds(2),
        timeout: Duration = .milliseconds(2_500),
        graceDuration: Duration = .seconds(3),
        graceSleeper: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        makeSocket: @escaping @Sendable (URL) -> any WebSocketTransport,
        onTeardown: @escaping @MainActor () -> Void,
        body: @MainActor (ChatStore) async throws -> Void
    ) async throws {
        let suite = "omarchik.probe.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let cacheRoot = FileManager.default.temporaryDirectory.appending(path: "omarchik-probe-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
        }
        let endpoint = try GatewayEndpoint("wss://example.com")
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let credentials = TestCredentials()
        credentials.save(
            Data("REDACTED_TEST_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: endpoint.origin)
        )
        let client = GatewayClient(
            credentials: credentials, probeFreshnessWindow: freshness, probeTimeout: timeout, makeSocket: makeSocket
        )
        let store = ChatStore(
            gateway: client, diagnostics: SilentDiagnostics(), cache: OfflineChatCache(root: cacheRoot),
            defaults: defaults, reconnectGraceDuration: graceDuration, graceSleeper: graceSleeper
        )
        let runner = Task { await store.start() }
        let teardown: @MainActor () async -> Void = {
            runner.cancel()
            await runner.value
            await client.stop()
            onTeardown()
        }
        do { try await body(store) } catch {
            await teardown()
            throw error
        }
        await teardown()
    }

    private func completeHandshake(on socket: ProbeSocket) async throws {
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n","ts":123}}"#)
        let connect = try await socket.nextRequest(method: "connect")
        socket.emit(
            """
            {"type":"res","id":"\(connect.id)","ok":true,"payload":{"type":"hello-ok","protocol":4,
            "auth":{"deviceToken":"REDACTED_TEST_TOKEN"},"policy":{"maxPayload":10485760,
            "maxBufferedBytes":33554432,"tickIntervalMs":30000}}}
            """
        )
    }

    private func waitForState(
        _ expected: ConnectionState, updates: inout AsyncStream<GatewayObservation>.Iterator
    ) async throws {
        while let obs = await updates.next() { if case .connection(expected, _) = obs.update { return } }
        throw GatewayError.disconnected
    }

    private func waitForProbing(
        _ expected: Bool, updates: inout AsyncStream<GatewayObservation>.Iterator
    ) async throws {
        while let obs = await updates.next() { if case .probing(let value) = obs.update, value == expected { return } }
        throw GatewayError.disconnected
    }

    private func waitForAlive(updates: inout AsyncStream<GatewayObservation>.Iterator) async throws {
        while let obs = await updates.next() { if case .foregroundAlive = obs.update { return } }
        throw GatewayError.disconnected
    }
    private func withClient(
        _ client: GatewayClient, sockets: [ProbeSocket], body: () async throws -> Void
    ) async throws {
        let cleanup: () async -> Void = {
            await client.stop()
            for socket in sockets {
                socket.drainPings()
                socket.close()
            }
        }
        do { try await body() } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @MainActor
    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
