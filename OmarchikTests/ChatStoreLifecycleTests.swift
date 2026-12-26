import Foundation
import Testing

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct ChatStoreLifecycleTests {
    @Test(.timeLimit(.minutes(1))) func nonContiguousSeqJumpsDoNotTriggerHistoryThrash() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initialHistory = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initialHistory.id, messages: "[]")
            await openTask.value

            harness.emitChat(session: "s1", runId: "r1", seq: 1, state: "delta", deltaText: "A")
            harness.emitChat(session: "s1", runId: "r1", seq: 4, state: "delta", deltaText: "B")
            harness.emitChat(session: "s1", runId: "r1", seq: 35, state: "delta", deltaText: "C")
            harness.emitChat(session: "s1", runId: "r1", seq: 35, state: "delta", deltaText: "DUP")
            harness.emitChat(session: "s1", runId: "r1", seq: 20, state: "delta", deltaText: "OLD")
            harness.emitChat(session: "s1", runId: "r1", seq: 84, state: "delta", deltaText: "D")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "ABCD" }
            #expect(harness.historyRequestCount == 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func lateSendAckDoesNotCancelTerminalRefreshOrDowngradeReconcile() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initialHistory = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initialHistory.id, messages: "[]")
            await openTask.value

            let draftID = UUID()
            let sendTask = Task { try await harness.store.send(text: "Hi", images: [], id: draftID, to: "s1") }
            let sendReq = try await harness.nextRequest(method: "chat.send")

            let run = draftID.uuidString
            let msg =
                #"{"role":"assistant","id":"m1","idempotencyKey":"\#(run)","content":[{"type":"text","text":"Done"}]}"#
            // Terminal final arrives while chat.send is still in flight.
            harness.emitChat(session: "s1", runId: run, seq: 1, state: "final", messageJSON: msg)
            let terminalHistory = try await harness.nextRequest(method: "chat.history")

            // Schedule reconcileRun=true while terminal refresh is blocked before send ACK.
            harness.store.scheduleRefresh("s1", reconcileRun: true)
            // Late chat.send ACK arrives while terminal history refresh is still in flight.
            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"\#(run)"}"#)
            _ = try await sendTask.value

            // Complete the in-flight terminal refresh; coalescer must not have cancelled it.
            harness.replyHistory(id: terminalHistory.id, messages: "[\(msg)]")
            // Trailing coalesced refresh carries a new distinct active run while preserving m1.
            let trailingHistory = try await harness.nextRequest(method: "chat.history")
            #expect(harness.store.chat("s1").messages.map(\.id) == ["m1"])
            harness.replyHistory(
                id: trailingHistory.id, messages: "[\(msg)]",
                inFlightRun: #"{"runId":"r-next","text":"Next run","sessionAbortable":true}"#
            )
            try await harness.waitUntil {
                harness.store.chat("s1").messages.map(\.id) == ["m1"]
                    && harness.store.chat("s1").run?.id == "r-next"
                    && harness.store.chat("s1").finishedReplies.isEmpty
                    && !harness.store.chat("s1").loading
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func sessionsRefreshRunsWhenNoSessionSelected() async throws {
        try await StoreHarness.withConnected(autoReplyInitialSessions: false) { harness in
            let req = try await harness.nextRequest(method: "sessions.list")
            harness.replyJSON(id: req.id, payload: #"{"sessions":[{"key":"s1","title":"Main"}]}"#)
            try await harness.waitUntil { harness.store.sessions.map(\.key) == ["s1"] }
        }
    }

    @Test(.timeLimit(.minutes(1))) func sendAliasingPreservesLogicalIDAndHandlesConflict() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            let draftID = UUID()
            let sendTask = Task { try await harness.store.send(text: "Hello", images: [], id: draftID, to: "s1") }
            let sendReq = try await harness.nextRequest(method: "chat.send")

            // Unrelated event arrives before ACK: must NOT be adopted, sets sawConflictingEventDuringSend.
            harness.emitChat(session: "s1", runId: "server-other-run", seq: 1, state: "delta", deltaText: "wrong")
            try await harness.waitUntil { harness.store.chat("s1").sawConflictingEventDuringSend }
            #expect(harness.store.chat("s1").run?.id == draftID.uuidString)
            #expect(harness.store.chat("s1").run?.text.isEmpty == true)

            // ACK confirms a different server runId; logicalID stays draftID.
            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"server-confirmed-run"}"#)
            _ = try await sendTask.value
            #expect(harness.store.chat("s1").run?.id == "server-confirmed-run")
            #expect(harness.store.chat("s1").run?.logicalID == draftID.uuidString)

            // Post-send refresh reconciles because sawConflictingEventDuringSend was set.
            let reconcileHistory = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(
                id: reconcileHistory.id,
                messages: "[]",
                inFlightRun: #"{"runId":"server-confirmed-run","text":"Reconciled","sessionAbortable":false}"#
            )
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Reconciled" }
        }
    }

    @Test(.timeLimit(.minutes(1))) func liveDeltaRacingReconnectTriggersAtMostOneFollowUp() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            // Trigger reconnect.
            await harness.client.retry()
            let second = harness.secondSocket
            harness.completeHandshake(on: second)

            // Baseline reconnect refresh starts.
            let baseline = try await harness.nextRequest(method: "chat.history", on: second)
            // Live non-replace delta arrives while baseline refresh is in flight.
            let delta1 = #"{"sessionKey":"s1","runId":"r-live","seq":2,"state":"delta","deltaText":"tail"}"#
            second.emit(#"{"type":"event","event":"chat","seq":2,"payload":\#(delta1)}"#)
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "tail" }

            // Baseline returns stale inFlightRun: must NOT overwrite live delta, and must schedule 1 follow-up.
            second.replyHistory(
                id: baseline.id,
                messages: "[]",
                inFlightRun: #"{"runId":"r-live","text":"stale","sessionAbortable":false}"#
            )
            let followUp = try await harness.nextRequest(method: "chat.history", on: second)
            // Another delta arrives during follow-up: must restore prefix without triggering a second follow-up.
            let delta2 = #"{"sessionKey":"s1","runId":"r-live","seq":3,"state":"delta","deltaText":"!"}"#
            second.emit(#"{"type":"event","event":"chat","seq":3,"payload":\#(delta2)}"#)
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "tail!" }
            second.replyHistory(
                id: followUp.id,
                messages: "[]",
                inFlightRun: #"{"runId":"r-live","text":"full tail!","sessionAbortable":false}"#
            )
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.store.chat("s1").run?.text == "full tail!")
            #expect(second.historyCount == 2)
        }
    }

    @Test(.timeLimit(.minutes(1))) func followUpSnapshotBeforeLaterDeltaStillRestoresPrefix() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            await harness.client.retry()
            let second = harness.secondSocket
            harness.completeHandshake(on: second)

            let baseline = try await harness.nextRequest(method: "chat.history", on: second)
            let delta1 = #"{"sessionKey":"s1","runId":"r-live","seq":2,"state":"delta","deltaText":"tail"}"#
            second.emit(#"{"type":"event","event":"chat","seq":2,"payload":\#(delta1)}"#)
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "tail" }
            second.replyHistory(
                id: baseline.id, messages: "[]",
                inFlightRun: #"{"runId":"r-live","text":"stale","sessionAbortable":false}"#
            )
            let followUp = try await harness.nextRequest(method: "chat.history", on: second)
            let delta2 = #"{"sessionKey":"s1","runId":"r-live","seq":3,"state":"delta","deltaText":"!"}"#
            second.emit(#"{"type":"event","event":"chat","seq":3,"payload":\#(delta2)}"#)
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "tail!" }
            // Snapshot captured "full tail" before "!" arrived: must restore prefix and keep "!".
            second.replyHistory(
                id: followUp.id, messages: "[]",
                inFlightRun: #"{"runId":"r-live","text":"full tail","sessionAbortable":false}"#
            )
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.store.chat("s1").run?.text == "full tail!")
            #expect(second.historyCount == 2)
        }
    }

    @Test(.timeLimit(.minutes(1))) func backgroundActiveSessionReconcilesIsolatedFromSelectedSession() async throws {
        try await StoreHarness.withConnected { harness in
            let openA = Task { await harness.store.open("sA") }
            let histA = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: histA.id, messages: "[]")
            await openA.value

            harness.emitChat(session: "sA", runId: "rA", seq: 1, state: "delta", deltaText: "from A")
            try await harness.waitUntil { harness.store.chat("sA").run?.text == "from A" }

            let openB = Task { await harness.store.open("sB") }
            let histB = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: histB.id, messages: "[]")
            await openB.value

            // Events for sA remain scoped to sA and never touch sB.
            harness.emitChat(session: "sA", runId: "rA", seq: 2, state: "delta", deltaText: " more")
            try await harness.waitUntil { harness.store.chat("sA").run?.text == "from A more" }
            #expect(harness.store.chat("sB").run == nil)

            // Reconnect refreshes both selected sB and active background sA.
            await harness.client.retry()
            let second = harness.secondSocket
            harness.completeHandshake(on: second)

            var seenKeys: Set<String> = []
            for _ in 0..<2 {
                let req = try await harness.nextRequest(method: "chat.history", on: second)
                if let key = req.sessionKey { seenKeys.insert(key) }
                second.replyHistory(id: req.id, messages: "[]")
            }
            #expect(seenKeys == ["sA", "sB"])
            try await harness.waitUntil { harness.store.chat("sA").run == nil }
        }
    }

    @Test(.timeLimit(.minutes(1))) func savedTokenAuthRejectionBlocksColdRestore() async throws {
        let suite = "omarchik.authblock.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let cacheRoot = FileManager.default.temporaryDirectory.appending(path: "omarchik-auth-\(UUID().uuidString)")
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let endpoint = try GatewayEndpoint("wss://example.com")
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let cache = OfflineChatCache(root: cacheRoot)
        let ctx = try await cache.activate(endpoint, replacingCredentials: false)
        await cache.storeSessions([ChatSession(key: "s1", title: "Cached")], in: ctx)

        let credentials = TestCredentials()
        let account = DeviceIdentity.tokenAccount(origin: endpoint.origin)
        credentials.save(Data("REDACTED_TEST_TOKEN".utf8), account: account)
        try await withStartedStore(credentials: credentials, cache: cache, defaults: defaults) { store1, socket in
            try await waitUntil { store1.sessions.map(\.key) == ["s1"] }
            socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n1","ts":1}}"#)
            let req = try await socket.nextRequest(method: "connect")
            socket.replyError(id: req.id, code: "AUTH_REVOKED")
            try await waitUntil { store1.needsSetup }
            #expect(store1.sessions.isEmpty && store1.isCacheBlocked(for: endpoint))
        }

        // Cold restart with fresh cache actor must NOT restore cached sessions while origin is blocked.
        let freshCache = OfflineChatCache(root: cacheRoot)
        try await withStartedStore(credentials: credentials, cache: freshCache, defaults: defaults) { store2, socket in
            socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n2","ts":2}}"#)
            _ = try await socket.nextRequest(method: "connect")
            #expect(store2.cacheContext == nil && store2.sessions.isEmpty)
        }
    }

    private func withStartedStore(
        credentials: TestCredentials, cache: OfflineChatCache, defaults: UserDefaults,
        body: (ChatStore, HarnessSocket) async throws -> Void
    ) async throws {
        let socket = HarnessSocket()
        let client = GatewayClient(credentials: credentials) { _ in socket }
        let store = ChatStore(gateway: client, diagnostics: SilentDiagnostics(), cache: cache, defaults: defaults)
        let run = Task { await store.start() }
        do {
            try await body(store, socket)
            run.cancel()
            await run.value
            await client.stop()
            socket.close()
        } catch {
            run.cancel()
            await run.value
            await client.stop()
            socket.close()
            throw error
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test(.timeLimit(.minutes(1))) func deltaFinalAndAuxOnlyTerminalAndSerializedPagingWorkCleanly() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initReq = try await harness.nextRequest(method: "chat.history")
            let msg0 = #"{"role":"assistant","id":"m0","content":[{"type":"text","text":"Start"}]}"#
            harness.replyJSON(
                id: initReq.id,
                payload: #"{"messages":[\#(msg0)],"deltaCursor":"d1","olderCursor":"o1","hasMore":true}"#
            )
            await openTask.value

            // 1) Delta has final for r-d, auxiliary tail omits it -> run still clears.
            harness.emitChat(session: "s1", runId: "r-d", seq: 1, state: "delta", deltaText: "Done")
            try await harness.waitUntil { harness.store.chat("s1").run?.id == "r-d" }
            let refresh1 = Task { await harness.store.refreshChat("s1") }
            let dReq1 = try await harness.nextRequest(method: "chat.history")
            let fin =
                #"{"role":"assistant","id":"m-fin","runId":"r-d","stopReason":"stop","#
                + #""content":[{"type":"text","text":"Done"}]}"#
            harness.replyJSON(id: dReq1.id, payload: #"{"kind":"delta","messages":[\#(fin)],"deltaCursor":"d2"}"#)
            let tReq1 = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: tReq1.id, payload: #"{"messages":[],"hasMore":false}"#)
            await refresh1.value
            #expect(harness.store.chat("s1").run == nil)

            // 2) Racing live delta keeps run active with no synthetic pending; stable refresh preserves prose.
            harness.emitChat(session: "s1", runId: "r-ab", seq: 1, state: "delta", deltaText: "Partial")
            try await harness.waitUntil { harness.store.chat("s1").run?.id == "r-ab" }
            let abRow =
                #"{"role":"assistant","id":"m-ab","runId":"r-ab","stopReason":"aborted","#
                + #""content":[{"type":"thinking","thinking":"hmm"}]}"#
            let raceRefresh = Task { await harness.store.refreshChat("s1") }
            let dRace = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: dRace.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d3"}"#)
            let tRace = try await harness.nextRequest(method: "chat.history")
            harness.emitChat(session: "s1", runId: "r-ab", seq: 2, state: "delta", deltaText: " prose")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Partial prose" }
            harness.replyJSON(id: tRace.id, payload: #"{"messages":[\#(abRow)],"hasMore":false}"#)
            let dReq2 = try await harness.nextRequest(method: "chat.history")
            #expect(harness.store.chat("s1").run?.id == "r-ab")
            #expect(harness.store.chat("s1").finishedReplies.isEmpty)
            harness.replyJSON(id: dReq2.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d4"}"#)
            let tReq2 = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: tReq2.id, payload: #"{"messages":[\#(abRow)],"hasMore":false}"#)
            await raceRefresh.value
            #expect(harness.store.chat("s1").run == nil)
            #expect(harness.store.chat("s1").finishedReplies.first?.reply.text == "Partial prose")
        }
    }

    @Test(.timeLimit(.minutes(1))) func pagingAndCoalescedRefreshNeverOverlapChatHistory() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initReq = try await harness.nextRequest(method: "chat.history")
            let msg0 = #"{"role":"assistant","id":"m0","content":[{"type":"text","text":"Start"}]}"#
            harness.replyJSON(
                id: initReq.id,
                payload: #"{"messages":[\#(msg0)],"deltaCursor":"d1","olderCursor":"o1","hasMore":true}"#
            )
            await openTask.value

            let olderTask = Task { await harness.store.loadOlderMessages("s1") }
            let olderReq = try await harness.nextRequest(method: "chat.history")
            #expect(olderReq.cursor == "o1")
            let countWhilePaging = harness.historyRequestCount
            let refreshTask = Task { await harness.store.refreshChat("s1") }
            try await harness.waitUntil { harness.store.pendingRefreshIntents["s1"]?.reconcileRun == true }
            #expect(harness.historyRequestCount == countWhilePaging)
            let oldMsg = #"{"role":"assistant","id":"m-old","content":[{"type":"text","text":"Old"}]}"#
            harness.replyJSON(id: olderReq.id, payload: #"{"messages":[\#(oldMsg)],"hasMore":false}"#)
            await olderTask.value
            let followDelta = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: followDelta.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d4"}"#)
            await refreshTask.value
            #expect(harness.store.chat("s1").deltaCursor == "d4")
        }
    }
}
