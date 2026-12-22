import Foundation
import Synchronization
import Testing

@testable import Omarchik

@Suite(.serialized)
struct SyncAndCacheEdgeTests {
    @MainActor
    @Test(.timeLimit(.minutes(1))) func supersededAuthRejectionIgnoredAndCurrentPreservesFailed() async throws {
        try await StoreHarness.withConnected { harness in
            let endpoint = try #require(harness.store.endpoint)
            let staleAttempt = UUID()
            let seed = ChatMessage(role: "assistant", id: "m-keep", content: [.text("Keep")])
            harness.store.chats["s1"] = Chat(messages: [seed])

            // Stale recorder (even on a different path of the same origin) leaves cache unblocked;
            // stale observation leaves needsSetup false and chats intact.
            let sameOriginOtherPath = try GatewayEndpoint("\(endpoint.origin)/old-path")
            harness.store.recordAuthRejection(for: sameOriginOtherPath, attempt: staleAttempt)
            #expect(harness.store.cacheContext != nil)
            harness.store.handleObservation(
                GatewayObservation(
                    endpoint: endpoint, update: .authRejected(scopeMismatch: false), attemptID: staleAttempt
                )
            )
            #expect(harness.store.needsSetup == false)
            #expect(harness.store.chat("s1").messages.map(\.id) == ["m-keep"])

            // Current attempt rejection triggers setup, clears chats, and subsequent .failed state is preserved.
            let currentAttempt = harness.store.credentialAttempt
            harness.store.recordAuthRejection(for: endpoint, attempt: currentAttempt)
            harness.store.handleObservation(
                GatewayObservation(
                    endpoint: endpoint, update: .authRejected(scopeMismatch: false), attemptID: currentAttempt
                )
            )
            #expect(harness.store.needsSetup == true)
            #expect(harness.store.chats.isEmpty)
            harness.store.handleObservation(
                GatewayObservation(
                    endpoint: endpoint, update: .connection(.failed("Authentication failed"), .fallback),
                    attemptID: currentAttempt
                )
            )
            #expect(harness.store.connectionState == .failed("Authentication failed"))
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func completedGraceTimerDoesNotClearNewerGraceWindow() async throws {
        let suite = "omarchik.grace.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let cacheRoot = FileManager.default.temporaryDirectory.appending(path: "omarchik-grace-\(UUID().uuidString)")
        let gates = Mutex<[CheckedContinuation<Void, any Error>]>([])
        defer {
            let remaining = gates.withLock { list -> [CheckedContinuation<Void, any Error>] in
                let copy = list
                list.removeAll()
                return copy
            }
            for waiter in remaining { waiter.resume(throwing: CancellationError()) }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
        }
        let store = ChatStore(
            gateway: GatewayClient(credentials: TestCredentials()) { _ in ProbeSocket() },
            diagnostics: SilentDiagnostics(),
            cache: OfflineChatCache(root: cacheRoot),
            defaults: defaults,
            reconnectGraceDuration: .seconds(5),
            graceSleeper: { _ in
                try await withCheckedThrowingContinuation { cont in
                    gates.withLock { $0.append(cont) }
                }
            }
        )
        store.startReconnectGrace()
        let firstTask = try #require(store.graceTask)
        while gates.withLock({ $0.count }) < 1 { try await Task.sleep(for: .milliseconds(5)) }
        // Start a second grace window before resuming the first waiter (simulating queued continuation).
        store.startReconnectGrace()
        let secondTask = try #require(store.graceTask)
        while gates.withLock({ $0.count }) < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let firstWaiter = gates.withLock { $0.removeFirst() }
        firstWaiter.resume()
        await firstTask.value
        #expect(store.reconnectGraceActive == true)
        let secondWaiter = gates.withLock { $0.removeFirst() }
        secondWaiter.resume()
        await secondTask.value
        #expect(store.reconnectGraceActive == false)
    }

    @Test func terminalOverlayImagesAndFinalIDFallbackAndActiveRunProse() {
        let imgA = ChatBlock.remoteImage("media://inbound/a.jpg")
        let imgB = ChatBlock.remoteImage("media://inbound/b.jpg")
        let histPartial = ChatMessage(
            role: "assistant", id: "h-1", content: [.text("Answer"), imgA], runId: "r-img", stopReason: "stop"
        )
        var pending = StreamingReply(id: "r-img")
        pending.finalMessage = ChatMessage(
            role: "assistant", id: "o-1", content: [.text("Overlay prose"), imgA, imgB], runId: "r-img"
        )
        pending.endState = .final
        #expect(!histPartial.commitsPending(pending))
        let items = ChatTimelineBuilder.build(
            messages: [histPartial], finishedReplies: [PendingReply(reply: pending)]
        )
        guard case .assistantTurn(let turn) = items.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(turn.finalMessage?.id == "h-1")
        #expect(turn.finalMessage?.content == [.text("Answer"), imgA, imgB])

        let histComplete = ChatMessage(
            role: "assistant", id: "h-2", content: [.text("Answer"), imgA, imgB], runId: "r-img", stopReason: "stop"
        )
        #expect(histComplete.commitsPending(pending))

        // Active run prose survives image-only stop row.
        let imgStop = ChatMessage(role: "assistant", id: "h-img", content: [imgA], runId: "r-live", stopReason: "stop")
        var active = StreamingReply(id: "r-live")
        active.text = "Still streaming"
        let liveItems = ChatTimelineBuilder.build(messages: [imgStop], activeRun: active)
        guard case .assistantTurn(let liveTurn) = liveItems.first else {
            Issue.record("Expected live assistantTurn")
            return
        }
        #expect(liveTurn.liveState?.text == "Still streaming")

        // Retained reply without runId attaches to thinking-only history row by finalMessage.id.
        let thinkingRow = ChatMessage(
            role: "assistant", id: "legacy-id", content: [.thinking("plan")], stopReason: "aborted"
        )
        var legacyPending = StreamingReply(id: "r-legacy")
        legacyPending.text = "Partial"
        legacyPending.finalMessage = ChatMessage(role: "assistant", id: "legacy-id", content: [.text("Partial")])
        legacyPending.endState = .aborted
        let legacyItems = ChatTimelineBuilder.build(
            messages: [thinkingRow], finishedReplies: [PendingReply(reply: legacyPending)]
        )
        #expect(legacyItems.count == 1)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func provisionalTailReordersAcrossRepeatsAndColdRestore() async throws {
        var chat = Chat()
        let msg1 = ChatMessage(role: "assistant", id: "m1", content: [.thinking("step")], runId: "r1")
        let msg2 = ChatMessage(role: "assistant", id: "m2", content: [.text("Done")], runId: "r1", stopReason: "stop")
        chat.applyProvisionalTailTerminals([msg2])
        chat.applyProvisionalTailTerminals([msg2])
        #expect(chat.messages.map(\.id) == ["m2"])
        #expect(chat.provisionalMessageIDs.contains("m2"))
        chat.applyDelta([msg1, msg2])
        #expect(chat.messages.map(\.id) == ["m1", "m2"])
        #expect(chat.provisionalMessageIDs.isEmpty)

        // Persisting with provisional rows forces window replacement and clears deltaCursor on cold restore.
        try await StoreHarness.withConnected { harness in
            var provisionalChat = Chat(messages: [msg2], deltaCursor: "cursor-1")
            provisionalChat.provisionalMessageIDs.insert("m2")
            await harness.store.persist(provisionalChat, for: "s-prov")
            await harness.store.restoreTranscript("s-prov")
            let restored = harness.store.chat("s-prov")
            #expect(restored.messages.map(\.id) == ["m2"])
            #expect(restored.deltaCursor == nil)
            #expect(restored.forceReplaceWindow == true)
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func auxiliaryTailSuccessorPreservesRunAWhenTerminalMissing() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: initial.id, payload: #"{"messages":[],"deltaCursor":"c1"}"#)
            await openTask.value

            harness.emitChat(session: "s1", runId: "run-A", seq: 1, state: "delta", deltaText: "Streamed A")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Streamed A" }

            let refreshTask = Task { await harness.store.refreshHistory("s1", reconcileRun: true) }
            let deltaReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: deltaReq.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"c2"}"#)
            let authTailReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(
                id: authTailReq.id,
                payload: #"{"messages":[],"inFlightRun":{"runId":"run-B","text":"Working B","sessionAbortable":true}}"#
            )
            await refreshTask.value

            let chat = harness.store.chat("s1")
            #expect(chat.run?.id == "run-B")
            #expect(chat.matchesCompletedRun("run-A"))
            #expect(chat.finishedReplies.first?.reply.id == "run-A")
            #expect(chat.finishedReplies.first?.reply.text == "Streamed A")
            #expect(chat.finishedReplies.first?.successorRunIDs.contains("run-B") == true)
        }
    }

    @Test func incompleteIncognitoPurgeSweepsOnFreshActivationAndCorruptMarkerRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "omarchik-sweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = try GatewayEndpoint("wss://example.com")
        let cache1 = OfflineChatCache(root: root)
        let ctx1 = try await cache1.activate(endpoint, replacingCredentials: false)
        await cache1.markIncognito("secret-s", in: ctx1)
        let markerURL = try #require(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
                .first { $0.lastPathComponent == "excluded-sessions.json" }
        )
        let folder = markerURL.deletingLastPathComponent()
        let digest = OfflineChatCache.digest("secret-s")
        let leftoverTranscript = folder.appending(path: "\(digest).json")
        let leftoverThumb = folder.appending(path: "\(digest)-thumb.image")
        let unrelated = folder.appending(path: "unrelated.txt")
        try Data("{}".utf8).write(to: leftoverTranscript)
        try Data([1, 2]).write(to: leftoverThumb)
        try Data("keep".utf8).write(to: unrelated)

        // Fresh activation must sweep leftover files before any read is called.
        let cache2 = OfflineChatCache(root: root)
        _ = try await cache2.activate(endpoint, replacingCredentials: false)
        #expect(!FileManager.default.fileExists(atPath: leftoverTranscript.path))
        #expect(!FileManager.default.fileExists(atPath: leftoverThumb.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))

        // Corrupt marker on activate -> restore marker -> access same context sweeps leftovers without reactivation.
        let validMarker = try Data(contentsOf: markerURL)
        try Data("{corrupt".utf8).write(to: markerURL, options: .atomic)
        let cache3 = OfflineChatCache(root: root)
        let ctx3 = try await cache3.activate(endpoint, replacingCredentials: false)
        try Data("{}".utf8).write(to: leftoverTranscript)
        try validMarker.write(to: markerURL, options: .atomic)
        _ = await cache3.sessions(in: ctx3)
        #expect(!FileManager.default.fileExists(atPath: leftoverTranscript.path))
    }

    @Test func overlayToolCallsDeduplicateAgainstHistoryWithoutInflatingSummary() {
        let histRow = ChatMessage(
            role: "assistant", id: "h-1",
            content: [
                .tool(kind: .call, callID: "c1", name: "search", detail: "q"),
                .text("Answer")
            ],
            runId: "r-tool", stopReason: "stop"
        )
        var pending = StreamingReply(id: "r-tool")
        pending.finalMessage = ChatMessage(
            role: "assistant", id: "e-1",
            content: [
                .tool(kind: .call, callID: "c1", name: "search", detail: "q"),
                .tool(kind: .result, callID: "c1", name: "search", detail: "ok"),
                .remoteImage("media://inbound/extra.png")
            ],
            runId: "r-tool", stopReason: "stop"
        )
        pending.endState = .final

        let items = ChatTimelineBuilder.build(messages: [histRow], finishedReplies: [PendingReply(reply: pending)])
        guard case .assistantTurn(let turn) = items.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        let calls = turn.workSteps.filter {
            if case .tool(_, .call, _, _, _) = $0 { return true }
            return false
        }
        let results = turn.workSteps.filter {
            if case .tool(_, .result, _, _, _) = $0 { return true }
            return false
        }
        #expect(calls.count == 1)
        #expect(results.count == 1)
        #expect(turn.summaryLabel == "Used 1 tool")

        // Anonymous calls and other call IDs are preserved.
        let filtered = ChatTimelineBuilder.unmatchedOverlayBlocks(
            from: [
                .tool(kind: .call, callID: "c1", name: "search", detail: "q"),
                .tool(kind: .call, callID: "c2", name: "fetch", detail: "u"),
                .tool(kind: .call, callID: nil, name: "anon", detail: nil)
            ],
            excluding: [.tool(id: "s1", kind: .call, callID: "c1", name: "search", detail: "q")]
        )
        #expect(filtered.count == 2)
    }

    @Test func mergeOverlayFinalPreservesPerImageSourceMessageIDs() {
        let imgA = ChatBlock.remoteImage("media://inbound/a.png")
        let imgB = ChatBlock.remoteImage("media://inbound/b.png")
        let imgC = ChatBlock.remoteImage("media://inbound/c.png")

        // Case 1: History row has nil ID and prose only; overlay supplies imgB with ID "e-1".
        let nilIDHist = ChatMessage(
            role: "assistant", id: nil, content: [.text("Prose")], runId: "r1", stopReason: "stop")
        var pendingNil = StreamingReply(id: "r1")
        pendingNil.finalMessage = ChatMessage(
            role: "assistant", id: "e-1", content: [.text("Overlay prose"), imgB], runId: "r1", stopReason: "stop"
        )
        pendingNil.endState = .final
        let nilItems = ChatTimelineBuilder.build(
            messages: [nilIDHist], finishedReplies: [PendingReply(reply: pendingNil)]
        )
        guard case .assistantTurn(let nilTurn) = nilItems.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(nilTurn.finalMessage?.content == [.text("Prose"), imgB])
        #expect(nilTurn.messageID(forRemoteImage: "media://inbound/b.png") == "e-1")

        // Case 2: Mixed history ("h-1", imgA) + overlay ("e-1", imgA + imgB) keeps distinct source IDs.
        let mixedHist = ChatMessage(
            role: "assistant", id: "h-1", content: [.text("Prose"), imgA], runId: "r2", stopReason: "stop"
        )
        var pendingMixed = StreamingReply(id: "r2")
        pendingMixed.finalMessage = ChatMessage(
            role: "assistant", id: "e-1", content: [.text("Prose"), imgA, imgB], runId: "r2", stopReason: "stop"
        )
        pendingMixed.endState = .final
        let mixedItems = ChatTimelineBuilder.build(
            messages: [mixedHist], finishedReplies: [PendingReply(reply: pendingMixed)]
        )
        guard case .assistantTurn(let mixedTurn) = mixedItems.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(mixedTurn.messageID(forRemoteImage: "media://inbound/a.png") == "h-1")
        #expect(mixedTurn.messageID(forRemoteImage: "media://inbound/b.png") == "e-1")

        // Case 3: Overlay image with nil overlay ID does not borrow historyRow.id.
        let nilOverlay = ChatMessage(role: "assistant", id: nil, content: [imgC], runId: "r2", stopReason: "stop")
        let merged = ChatTimelineBuilder.mergeOverlayFinal(nilOverlay, into: mixedHist)
        let turnNilOverlay = AssistantTurn(
            id: "t", runId: "r2", workSteps: [], finalMessage: merged.message, liveState: nil, summaryLabel: nil,
            finalRemoteImageMessageIDs: merged.remoteImageMessageIDs
        )
        #expect(turnNilOverlay.messageID(forRemoteImage: "media://inbound/a.png") == "h-1")
        #expect(turnNilOverlay.messageID(forRemoteImage: "media://inbound/c.png") == nil)
    }

    @Test func upgradeFinishedReplyPreservesAnchorAndSuccessorRunIDs() {
        var chat = Chat()
        chat.messages = [ChatMessage(role: "user", id: "u-anchor", content: [.text("Hi")])]
        var initial = StreamingReply(id: "r-part")
        initial.text = "Partial"
        initial.endState = .final
        chat.recordFinishedReply(initial)
        chat.recordSuccessorRun("r-succ")

        var upgraded = StreamingReply(id: "r-part")
        upgraded.finalMessage = ChatMessage(
            role: "assistant", id: "m-late", content: [.text("Final")], runId: "r-part", stopReason: "stop"
        )
        upgraded.endState = .final
        chat.upgradeFinishedReply(upgraded)

        #expect(chat.finishedReplies.count == 1)
        #expect(chat.finishedReplies.first?.anchorMessageID == "u-anchor")
        #expect(chat.finishedReplies.first?.successorRunIDs == ["r-succ"])
        #expect(chat.finishedReplies.first?.reply.finalMessage?.id == "m-late")
        #expect(chat.finishedReplies.first?.reply.text == "Partial")
    }
}
