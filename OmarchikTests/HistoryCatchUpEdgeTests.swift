import Foundation
import Synchronization
import Testing

@testable import Omarchik

struct HistoryCatchUpEdgeTests {
    @Test func responseErrorMapsAuthRateLimitedAndRetryHintBeforeAuthPrefix() throws {
        let direct = try JSONDecoder().decode(
            ResponseError.self, from: Data(#"{"code":"AUTH_RATE_LIMITED","retryAfterMs":4500}"#.utf8)
        )
        #expect(direct.gatewayError == .rateLimited)
        #expect(direct.gatewayError.connectionCanRetry == true)
        #expect(direct.retryDelayMs == 4_500)

        let nested = try JSONDecoder().decode(
            ResponseError.self,
            from: Data(#"{"code":"UNAUTHORIZED","details":{"code":"AUTH_RATE_LIMITED","retryAfterMs":600000}}"#.utf8)
        )
        #expect(nested.gatewayError == .rateLimited)
        #expect(nested.retryDelayMs == 600_000)

        let revoked = try JSONDecoder().decode(
            ResponseError.self, from: Data(#"{"code":"AUTH_REVOKED","retryAfterMs":500}"#.utf8)
        )
        #expect(revoked.gatewayError == .authentication)
        #expect(revoked.gatewayError.connectionCanRetry == false)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func authRateLimitedKeepsCacheAndHonorsRetryHintAcrossForeground() async throws {
        let suite = "omarchik.ratelimit.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cacheRoot = FileManager.default.temporaryDirectory.appending(path: "omarchik-rl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let endpoint = try GatewayEndpoint("wss://example.com")
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let cache = OfflineChatCache(root: cacheRoot)
        let seedCtx = try await cache.activate(endpoint, replacingCredentials: false)
        await cache.storeSessions([ChatSession(key: "s1", title: "Cached")], in: seedCtx)

        let credentials = TestCredentials()
        credentials.save(
            Data("REDACTED_TEST_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: endpoint.origin))
        let first = HarnessSocket()
        let openCount = Mutex(0)
        let client = GatewayClient(credentials: credentials) { _ in
            let index = openCount.withLock { count -> Int in
                defer { count += 1 }
                return count
            }
            return index == 0 ? first : HarnessSocket()
        }
        let store = ChatStore(gateway: client, diagnostics: SilentDiagnostics(), cache: cache, defaults: defaults)
        let startTask = Task { await store.start() }
        defer { startTask.cancel() }

        first.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n1","ts":1}}"#)
        let connect1 = try await first.nextRequest(method: "connect")
        let beforeError = ContinuousClock.now
        let err = #"{"code":"AUTH_RATE_LIMITED","details":{"code":"AUTH_RATE_LIMITED","retryAfterMs":30000}}"#
        first.emit(#"{"type":"res","id":"\#(connect1.id)","ok":false,"error":\#(err)}"#)

        let deadline = ContinuousClock.now + .seconds(5)
        while await !client.isSleepingBackoff {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.needsSetup == false)
        #expect(store.isCacheBlocked(for: endpoint) == false)
        #expect(store.sessions.map(\.key) == ["s1"])
        #expect(store.connectionState == .connecting)
        let rateLimitedUntil = try #require(await client.rateLimitedUntil)
        #expect(rateLimitedUntil >= beforeError.advanced(by: .seconds(30)))

        // Foregrounding during an active rate-limit window must NOT bypass the server wait.
        await store.sceneChanged(isActive: true).value
        try await Task.sleep(for: .milliseconds(50))
        #expect(openCount.withLock { $0 } == 1)
        await client.stop()
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func silentAbortClearsRunAndAcceptsDelayedTerminal() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: initial.id, payload: #"{"messages":[],"deltaCursor":"c1"}"#)
            await openTask.value

            // 1) Empty silent abort clears current.run and leaves no stale finishedReplies.
            harness.emitChat(session: "s1", runId: "r-empty", seq: 1, state: "status")
            try await harness.waitUntil { harness.store.chat("s1").run?.id == "r-empty" }
            let emptyRefresh = Task { await harness.store.refreshHistory("s1", reconcileRun: true) }
            let emptyDelta = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: emptyDelta.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"c2"}"#)
            let emptyTail = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: emptyTail.id, payload: #"{"messages":[],"hasMore":false}"#)
            await emptyRefresh.value
            #expect(harness.store.chat("s1").run == nil)
            #expect(harness.store.chat("s1").finishedReplies.isEmpty)

            // 2) Partial silent abort clears run, preserves text, rejects stale delta, accepts delayed terminal.
            harness.emitChat(session: "s1", runId: "r-part", seq: 1, state: "delta", deltaText: "Partial answer")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Partial answer" }
            let partialRefresh = Task { await harness.store.refreshHistory("s1", reconcileRun: true) }
            let partialDelta = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: partialDelta.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"c3"}"#)
            let partialTail = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: partialTail.id, payload: #"{"messages":[],"hasMore":false}"#)
            await partialRefresh.value
            #expect(harness.store.chat("s1").run == nil)
            #expect(harness.store.chat("s1").finishedReplies.count == 1)
            #expect(harness.store.chat("s1").finishedReplies.first?.reply.text == "Partial answer")

            // Stale delta cannot reopen inferred-ended run.
            harness.emitChat(session: "s1", runId: "r-part", seq: 2, state: "delta", deltaText: " stale")
            try await Task.sleep(for: .milliseconds(30))
            #expect(harness.store.chat("s1").run == nil)

            // User switches away and a successor run is active; delayed terminal upgrades in place without clearing B.
            harness.store.close("s1")
            harness.store.chats["s1"]?.run = StreamingReply(id: "r-succ")
            let finalJSON = """
                {"sessionKey":"s1","runId":"r-part","seq":3,"state":"final",
                "message":{"role":"assistant","id":"m-late","stopReason":"stop",
                "content":[{"type":"text","text":"Final answer"}]}}
                """
            harness.currentSocket.emit(#"{"type":"event","event":"chat","seq":3,"payload":\#(finalJSON)}"#)
            try await harness.waitUntil {
                harness.store.chat("s1").finishedReplies.first?.reply.finalMessage?.id == "m-late"
            }
            #expect(harness.store.chat("s1").run?.id == "r-succ")
            #expect(harness.store.chat("s1").finishedReplies.count == 1)
            #expect(harness.store.chat("s1").matchesCompletedRun("r-part"))
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func silentAbortAuthTailKeepsRunWhenConcurrentDeltaArrives() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: initial.id, payload: #"{"messages":[],"deltaCursor":"c1"}"#)
            await openTask.value

            harness.emitChat(session: "s1", runId: "r-race", seq: 1, state: "delta", deltaText: "Start")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Start" }

            let refreshTask = Task { await harness.store.refreshHistory("s1", reconcileRun: true) }
            let deltaReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: deltaReq.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"c2"}"#)
            let tailReq = try await harness.nextRequest(method: "chat.history")

            // Concurrent live delta arrives before authTail returns -> request no longer owns run.
            harness.emitChat(session: "s1", runId: "r-race", seq: 2, state: "delta", deltaText: " more")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Start more" }
            harness.replyJSON(id: tailReq.id, payload: #"{"messages":[],"hasMore":false}"#)
            await refreshTask.value
            #expect(harness.store.chat("s1").run?.text == "Start more")
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func failedOriginPurgeKeepsCurrentGatewayConnected() async throws {
        try await StoreHarness.withConnected { harness in
            let endpointB = try GatewayEndpoint("wss://other.example.com")
            let ctxB = try await harness.cache.activate(endpointB, replacingCredentials: false)
            await harness.cache.storeSessions([ChatSession(key: "b1", title: "B")], in: ctxB)
            // Restore active cache context to origin A, then make cache root read-only so forget(B) fails.
            let endpointA = try GatewayEndpoint("wss://example.com")
            _ = try await harness.cache.activate(endpointA, replacingCredentials: false)
            let rootURL = harness.cacheRoot
            let folderB = rootURL.appending(path: OfflineChatCache.digest(endpointB.origin))
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootURL.path)
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folderB.path)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folderB.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rootURL.path)

            await #expect(throws: Error.self) {
                try await harness.store.connect(address: "wss://other.example.com", token: "REDACTED_NEW_TOKEN")
            }
            #expect(harness.store.connectionState == .connected)
            #expect(harness.store.endpoint == endpointA)
            #expect(harness.store.replacingCredentials == false)

            // Origin A remains usable for both live events and RPC requests.
            let openTask = Task { await harness.store.open("s-a") }
            let histReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: histReq.id, payload: #"{"messages":[],"hasMore":false}"#)
            await openTask.value
            harness.emitChat(session: "s-a", runId: "r-a", seq: 1, state: "delta", deltaText: "Still alive")
            try await harness.waitUntil { harness.store.chat("s-a").run?.text == "Still alive" }
        }
    }
}
