import Foundation
import Synchronization
import Testing

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct OpenRestoreAndOptimisticSendTests {
    @Test(.timeLimit(.minutes(1))) func openRestoreMergesWithLiveRunAndInvalidatesStaleOpen() async throws {
        let env = try await makeGatedRestoreEnv()
        defer { env.cleanup() }

        // 1) Stale close invalidates an in-flight open before its disk read resolves.
        let staleOpen = Task { await env.store.open("s1") }
        try await env.enteredFirst.wait()
        env.store.close("s1")
        env.releaseFirst.release()
        await staleOpen.value
        #expect(env.store.chats["s1"] == nil)

        // 2) Reopen s1: live chat event arrives while second disk read is held, then cached baseline merges cleanly.
        let openTask = Task { await env.store.open("s1") }
        try await env.enteredSecond.wait()
        let liveDelta = #"{"sessionKey":"s1","runId":"r-live","seq":1,"state":"delta","deltaText":"Streaming"}"#
        env.store.handle(.chat(try JSONDecoder().decode(ChatEvent.self, from: Data(liveDelta.utf8))))
        #expect(env.store.chat("s1").run?.text == "Streaming")
        #expect(!env.store.chat("s1").hasBaseline)
        env.releaseSecond.release()
        let histReq = try await env.socket.nextRequest(method: "chat.history")
        #expect(env.store.chat("s1").messages.map(\.id) == ["cached-1"])
        #expect(env.store.chat("s1").run?.text == "Streaming")
        #expect(env.store.chat("s1").hasBaseline && env.store.chat("s1").hasCompletedInitialLoad)
        let inFlight = #"{"runId":"r-live","text":"Streaming"}"#
        env.socket.replyJSON(
            id: histReq.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d1","inFlightRun":\#(inFlight)}"#
        )
        await openTask.value
    }

    @Test(.timeLimit(.minutes(1))) func optimisticSendPreservesStableIDsOrderingAndNoDiskLeak() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initReq = try await harness.nextRequest(method: "chat.history")
            let older = #"{"role":"assistant","id":"m-old","content":[{"type":"text","text":"Older"}]}"#
            harness.replyHistory(id: initReq.id, messages: "[\(older)]")
            await openTask.value

            let draftID = UUID()
            let runID = draftID.uuidString
            let sendTask = Task {
                try await harness.store.send(text: "New prompt", images: [], id: draftID, to: "s1")
            }
            let sendReq = try await harness.nextRequest(method: "chat.send")

            // Local turn is memory-only (outside messages) and emitted one-shot intent.
            let intent = try #require(harness.store.pendingLocalSendIntent)
            #expect(intent.userPresentationID == "local:\(runID):user")
            #expect(harness.store.chat("s1").messages.map(\.id) == ["m-old"])
            #expect(harness.store.chat("s1").localTurns.count == 1)
            harness.store.consumeLocalSendIntent(intent.attemptID)
            #expect(harness.store.pendingLocalSendIntent == nil)

            // Persist must NOT write optimistic local turns to disk cache.
            await harness.store.persist(harness.store.chat("s1"), for: "s1")
            let ctx = try #require(harness.store.cacheContext)
            let disk = try #require(await harness.cache.transcript(for: "s1", in: ctx))
            #expect(disk.messages.map(\.id) == ["m-old"])

            // Terminal reply arrives before user echo in history: ordering must be [A, U, F], never [A, F, U].
            let finalJSON =
                #"{"role":"assistant","id":"m-fin","runId":"\#(runID)","stopReason":"stop","#
                + #""content":[{"type":"text","text":"Answer"}]}"#
            harness.emitChat(session: "s1", runId: runID, seq: 1, state: "final", messageJSON: finalJSON)
            let termHist = try await harness.nextRequest(method: "chat.history")
            let preHistoryTimeline = timeline(harness.store.chat("s1"))
            #expect(preHistoryTimeline.map(\.id) == ["msg:m-old#1", "local:\(runID):user", "local:\(runID):assistant"])

            // Persisted assistant-only history (before user echo or ACK) still places U before F.
            let userEcho =
                #"{"role":"user","id":"m-user","idempotencyKey":"server-r2:user","#
                + #""content":[{"type":"text","text":"New prompt"}]}"#
            let serverFinal =
                #"{"role":"assistant","id":"m-fin","runId":"server-r2","stopReason":"stop","#
                + #""content":[{"type":"text","text":"Answer"}]}"#
            harness.replyHistory(id: termHist.id, messages: "[\(older),\(userEcho),\(serverFinal)]")
            try await harness.waitUntil { harness.store.chat("s1").messages.map(\.id) == ["m-old", "m-user", "m-fin"] }

            // Before ACK arrives, unambiguous m-fin resolves the server-r2 alias with no duplicate rows (3 -> 3 -> 3).
            let midHistoryTimeline = timeline(harness.store.chat("s1"))
            #expect(midHistoryTimeline.map(\.id) == ["msg:m-old#1", "local:\(runID):user", "local:\(runID):assistant"])
            #expect(harness.store.chat("s1").localTurns.isEmpty)

            // Late ACK delivers server-r2 alias: keeps stable IDs and no duplicates.
            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"server-r2"}"#)
            #expect(try await sendTask.value == .accepted)
            #expect(harness.store.chat("s1").localTurns.isEmpty)
            let postHistoryTimeline = timeline(harness.store.chat("s1"))
            #expect(postHistoryTimeline.map(\.id) == ["msg:m-old#1", "local:\(runID):user", "local:\(runID):assistant"])
            let followUp = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: followUp.id, messages: "[\(older),\(userEcho),\(serverFinal)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }
        }
    }

    @Test func lostACKWithAliasedServerHistoryStillReconcilesWithoutDuplicates() {
        var chat = Chat()
        let older = ChatMessage(role: "assistant", id: "m-old", content: [.text("Older")])
        chat.messages = [older]
        let local = LocalUserTurn(draftID: "d-lost", text: "Prompt", imagePreviews: [])
        chat.upsertLocalTurn(local)
        var reply = StreamingReply(id: "d-lost", logicalID: "d-lost")
        reply.finalMessage = ChatMessage(
            role: "assistant", id: "m-fin-lost", content: [.text("Answer")], runId: "d-lost", stopReason: "stop"
        )
        reply.endState = .final
        chat.recordFinishedReply(reply)
        chat.setLocalTurnState(.ambiguous, for: "d-lost")

        let serverUser = ChatMessage(
            role: "user", id: "m-user-lost", content: [.text("Prompt")], idempotencyKey: "srv-99:user"
        )
        let serverFinal = ChatMessage(
            role: "assistant", id: "m-fin-lost", content: [.text("Answer")], runId: "srv-99", stopReason: "stop"
        )
        let history = ChatHistory(
            messages: [older, serverUser, serverFinal], kind: nil, deltaCursor: "d1", olderCursor: nil,
            hasMore: false, windowReset: nil, nextOffset: nil, inFlightRun: nil
        )
        chat.applyHistory(history)
        #expect(chat.localTurns.isEmpty)
        #expect(chat.finishedReplies.isEmpty)
        #expect(timeline(chat).map(\.id) == ["msg:m-old#1", "local:d-lost:user", "local:d-lost:assistant"])
    }

    @Test func conflictingACKIsNotOverwrittenBySharedMessageID() {
        var chat = Chat()
        chat.upsertLocalTurn(LocalUserTurn(draftID: "d-ack", text: "Prompt A", imagePreviews: []))
        chat.confirmLocalTurnAlias("run-A", for: "d-ack")
        chat.setLocalTurnState(.accepted, for: "d-ack")
        var replyA = StreamingReply(id: "run-A", logicalID: "d-ack")
        replyA.text = "Answer A"
        replyA.finalMessage = ChatMessage(
            role: "assistant", id: "m-shared", content: [.text("Answer A")], runId: "run-A", stopReason: "stop"
        )
        replyA.endState = .final
        chat.recordFinishedReply(replyA)

        let historyB = ChatMessage(
            role: "assistant", id: "m-shared", content: [.text("Answer B")], runId: "run-B", stopReason: "stop"
        )
        let history = ChatHistory(
            messages: [historyB], kind: nil, deltaCursor: "d1", olderCursor: nil,
            hasMore: false, windowReset: nil, nextOffset: nil, inFlightRun: nil
        )
        chat.applyHistory(history)
        #expect(!chat.matchesCompletedRun("run-B"))
        #expect(chat.localTurnIdentities.last?.aliases == ["d-ack", "run-A"])
        #expect(chat.finishedReplies.count == 1)
        #expect(chat.finishedReplies.first?.reply.id == "run-A")
        let items = timeline(chat)
        #expect(items.map(\.id) == ["run:run-B", "local:d-ack:user", "local:d-ack:assistant"])
    }

    @Test func assistantOnlyHistoryRetainsLocalUserBeforeAssistantUntilUserEchoArrives() {
        var chat = Chat()
        let older = ChatMessage(role: "assistant", id: "m-old", content: [.text("Older")])
        chat.messages = [older]
        let local = LocalUserTurn(draftID: "r1", text: "Prompt", imagePreviews: [])
        chat.upsertLocalTurn(local)
        chat.setLocalTurnState(.accepted, for: "r1")
        let assistantOnly = ChatMessage(
            role: "assistant", id: "m-fin", content: [.text("Answer")], runId: "r1", stopReason: "stop"
        )
        let delta = ChatHistory(
            messages: [assistantOnly], kind: "delta", deltaCursor: "d1", olderCursor: nil,
            hasMore: false, windowReset: nil, nextOffset: nil, inFlightRun: nil
        )
        chat.applyHistory(delta)
        #expect(chat.localTurns.count == 1)
        #expect(timeline(chat).map(\.id) == ["msg:m-old#1", "local:r1:user", "local:r1:assistant"])

        let tail = ChatHistory(
            messages: [older, assistantOnly], kind: nil, deltaCursor: "d2", olderCursor: nil,
            hasMore: false, windowReset: nil, nextOffset: nil, inFlightRun: nil
        )
        chat.applyHistory(tail)
        #expect(chat.localTurns.count == 1)
        #expect(timeline(chat).map(\.id) == ["msg:m-old#1", "local:r1:user", "local:r1:assistant"])

        // Delayed user echo delta arrives after m-fin: overlay releases and real m-user stays before m-fin.
        let delayedUser = ChatMessage(
            role: "user", id: "m-user", content: [.text("Prompt")], idempotencyKey: "r1:user"
        )
        let userDelta = ChatHistory(
            messages: [delayedUser], kind: "delta", deltaCursor: "d3", olderCursor: nil,
            hasMore: false, windowReset: nil, nextOffset: nil, inFlightRun: nil
        )
        chat.applyHistory(userDelta)
        #expect(chat.localTurns.isEmpty)
        let afterEcho = timeline(chat)
        #expect(afterEcho.map(\.id) == ["msg:m-old#1", "local:r1:user", "local:r1:assistant"])
        if case .user(_, let msg) = afterEcho[1] {
            #expect(msg.id == "m-user")
        } else {
            Issue.record("Expected real user message at index 1")
        }
    }

    @Test(.timeLimit(.minutes(1))) func ambiguousRejectAndStaleSendOutcomesBehaveExplicitly() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: initReq.id, payload: #"{"messages":[],"deltaCursor":"d0"}"#)
            await openTask.value

            // 1) Definitive server rejection rolls back local turn and cancels intent.
            let rejectedID = UUID()
            let rejectTask = Task {
                try await harness.store.send(text: "Bad", images: [], id: rejectedID, to: "s1")
            }
            let rejectReq = try await harness.nextRequest(method: "chat.send")
            harness.replyError(id: rejectReq.id, code: "REJECTED")
            await #expect(throws: GatewayError.rejected) { try await rejectTask.value }
            #expect(harness.store.chat("s1").localTurns.isEmpty)
            #expect(harness.store.pendingLocalSendIntent == nil)

            // 2) Ambiguous post-dispatch with delta cursor fetches authTail and retires on confirmed absence.
            let ambigID = UUID()
            let ambigTask = Task {
                try await harness.store.send(text: "Maybe", images: [], id: ambigID, to: "s1")
            }
            _ = try await harness.nextRequest(method: "chat.send")
            ambigTask.cancel()
            let ambigOutcome = try await ambigTask.value
            if case .ambiguous = ambigOutcome {
                #expect(harness.store.chat("s1").localTurns.first?.state == .ambiguous)
                #expect(harness.store.chat("s1").messages.isEmpty)
            } else {
                Issue.record("Expected .ambiguous outcome, got \(ambigOutcome)")
            }
            let deltaReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: deltaReq.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d1"}"#)
            let authTailReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: authTailReq.id, payload: #"{"messages":[],"hasMore":false}"#)
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.store.chat("s1").localTurns.isEmpty)

            // 2b) Positive authTail recovers accepted user + assistant when delta missed them.
            try await verifyPositiveAuthTailRecovery(harness: harness)

            // 3) Connection reset mid-send returns .staleConnection (never .accepted).
            let staleID = UUID()
            let staleTask = Task {
                try await harness.store.send(text: "Stale", images: [], id: staleID, to: "s1")
            }
            let staleReq = try await harness.nextRequest(method: "chat.send")
            harness.store.resetChats()
            harness.replyJSON(id: staleReq.id, payload: #"{"runId":"r-stale"}"#)
            #expect(try await staleTask.value == .staleConnection)
            #expect(harness.store.pendingLocalSendIntent == nil)
        }
    }

    private func verifyPositiveAuthTailRecovery(harness: StoreHarness) async throws {
        let acceptedID = UUID()
        let acceptedTask = Task {
            try await harness.store.send(text: "Accepted", images: [], id: acceptedID, to: "s1")
        }
        _ = try await harness.nextRequest(method: "chat.send")
        acceptedTask.cancel()
        _ = try await acceptedTask.value
        let delta2 = try await harness.nextRequest(method: "chat.history")
        let accUser =
            #"{"role":"user","id":"u-acc","idempotencyKey":"\#(acceptedID.uuidString):user","#
            + #""content":[{"type":"text","text":"Accepted"}]}"#
        let accFin =
            #"{"role":"assistant","id":"a-acc","runId":"\#(acceptedID.uuidString)","stopReason":"stop","#
            + #""content":[{"type":"text","text":"Recovered"}]}"#
        // Split delta/tail: delta carries only u-acc, while authTail carries u-acc + a-acc.
        harness.replyJSON(id: delta2.id, payload: #"{"kind":"delta","messages":[\#(accUser)],"deltaCursor":"d2"}"#)
        let authTail2 = try await harness.nextRequest(method: "chat.history")
        harness.replyJSON(id: authTail2.id, payload: #"{"messages":[\#(accUser),\#(accFin)],"hasMore":false}"#)
        try await harness.waitUntil { !harness.store.chat("s1").loading }
        #expect(harness.store.chat("s1").localTurns.isEmpty)
        #expect(harness.store.chat("s1").messages.map(\.id) == ["u-acc", "a-acc"])
        #expect(harness.store.chat("s1").matchesCompletedRun(acceptedID.uuidString))

        // Unchanged retry of already-recovered turn must not create a phantom run or duplicated turn.
        let retryOutcome = try await harness.store.send(text: "Accepted", images: [], id: acceptedID, to: "s1")
        #expect(retryOutcome == .accepted)
        let afterRetry = harness.store.chat("s1")
        #expect(afterRetry.run == nil)
        #expect(!afterRetry.sending)
        #expect(afterRetry.localTurns.isEmpty)
        #expect(timeline(afterRetry).count == 2)
    }

    private struct GatedRestoreEnv {
        let store: ChatStore
        let socket: ProbeSocket
        let enteredFirst: LatchedGate
        let releaseFirst: LatchedGate
        let enteredSecond: LatchedGate
        let releaseSecond: LatchedGate
        let cleanup: @MainActor () -> Void
    }

    private func makeGatedRestoreEnv() async throws -> GatedRestoreEnv {
        let suite = "omarchik.restore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        let endpoint = try GatewayEndpoint("wss://example.com")
        let cache = OfflineChatCache(root: root)
        let ctx = try await cache.activate(endpoint, replacingCredentials: false)
        let cachedMsg = ChatMessage(role: "assistant", id: "cached-1", content: [.text("Older cached")])
        await cache.storeTranscript(
            CachedTranscript(messages: [cachedMsg], deltaCursor: "d0", olderPage: nil), for: "s1", in: ctx
        )
        let (enteredFirst, releaseFirst) = (LatchedGate(), LatchedGate())
        let (enteredSecond, releaseSecond) = (LatchedGate(), LatchedGate())
        let readCount = Mutex(0)
        let socket = ProbeSocket()
        let credentials = TestCredentials()
        credentials.save(
            Data("REDACTED_TEST_TOKEN".utf8), account: DeviceIdentity.tokenAccount(origin: endpoint.origin)
        )
        defaults.set(endpoint.url.absoluteString, forKey: "gateway.url")
        let gateway = GatewayClient(credentials: credentials) { _ in socket }
        let store = ChatStore(
            gateway: gateway, diagnostics: SilentDiagnostics(), cache: cache,
            readCachedTranscript: { key, context in
                let idx = readCount.withLock { count in
                    count += 1
                    return count
                }
                let gate = idx == 1 ? (enteredFirst, releaseFirst) : (enteredSecond, releaseSecond)
                gate.0.release()
                try? await gate.1.wait()
                return await cache.transcript(for: key, in: context)
            }, defaults: defaults
        )
        let runner = Task { await store.start() }
        try await completeConnect(socket: socket, store: store)
        return GatedRestoreEnv(
            store: store, socket: socket,
            enteredFirst: enteredFirst, releaseFirst: releaseFirst,
            enteredSecond: enteredSecond, releaseSecond: releaseSecond
        ) {
            runner.cancel()
            releaseFirst.release()
            releaseSecond.release()
            Task { await gateway.stop() }
            socket.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func completeConnect(socket: ProbeSocket, store: ChatStore) async throws {
        socket.emit(#"{"type":"event","event":"connect.challenge","payload":{"nonce":"n1","ts":1}}"#)
        let connectReq = try await socket.nextRequest(method: "connect")
        socket.replyJSON(
            id: connectReq.id,
            payload: """
                {"type":"hello-ok","protocol":4,"auth":{"deviceToken":"REDACTED_TEST_TOKEN"},
                "policy":{"maxPayload":10485760,"maxBufferedBytes":33554432,"tickIntervalMs":30000}}
                """
        )
        let listReq = try await socket.nextRequest(method: "sessions.list")
        socket.replyJSON(id: listReq.id, payload: #"{"sessions":[{"key":"s1","title":"Main"}]}"#)
        while store.connectionState != .connected || store.cacheContext == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func timeline(_ chat: Chat) -> [ChatTimelineItem] {
        ChatTimelineBuilder.build(
            messages: chat.messages, activeRun: chat.run, finishedReplies: chat.finishedReplies,
            localTurns: chat.localTurns, localTurnIdentities: chat.localTurnIdentities
        )
    }
}
