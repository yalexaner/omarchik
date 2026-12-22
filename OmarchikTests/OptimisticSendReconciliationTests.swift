import Foundation
import Testing

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct OptimisticSendReconciliationTests {
    @Test(.timeLimit(.minutes(1))) func lostACKActiveRunSurvivesBothDeltaVariants() async throws {
        for nonEmptyDelta in [true, false] {
            try await StoreHarness.withConnected { harness in
                try await verifyLostACKActiveRun(harness: harness, nonEmptyDelta: nonEmptyDelta)
            }
        }
    }

    private func verifyLostACKActiveRun(harness: StoreHarness, nonEmptyDelta: Bool) async throws {
        let openTask = Task { await harness.store.open("s1") }
        let initReq = try await harness.nextRequest(method: "chat.history")
        harness.replyJSON(id: initReq.id, payload: #"{"messages":[],"deltaCursor":"d0"}"#)
        await openTask.value

        let draftID = UUID()
        let runID = draftID.uuidString
        let sendTask = Task {
            try await harness.store.send(text: "Keep running", images: [], id: draftID, to: "s1")
        }
        _ = try await harness.nextRequest(method: "chat.send")
        sendTask.cancel()
        _ = try await sendTask.value

        let userRow =
            #"{"role":"user","id":"u-live","idempotencyKey":"\#(runID):user","#
            + #""content":[{"type":"text","text":"Keep running"}]}"#
        let proseRow =
            #"{"role":"assistant","id":"a-live","runId":"\#(runID)","#
            + #""content":[{"type":"text","text":"Partial"}]}"#
        let deltaReq = try await harness.nextRequest(method: "chat.history")
        let deltaMessages = nonEmptyDelta ? "[\(userRow),\(proseRow)]" : "[]"
        harness.replyJSON(
            id: deltaReq.id,
            payload: #"{"kind":"delta","messages":\#(deltaMessages),"deltaCursor":"d1"}"#
        )

        let tailReq = try await harness.nextRequest(method: "chat.history")
        let inFlight = #"{"runId":"\#(runID)","text":"Partial","sessionAbortable":true}"#
        harness.replyJSON(
            id: tailReq.id,
            payload: #"{"messages":[\#(userRow),\#(proseRow)],"hasMore":false,"inFlightRun":\#(inFlight)}"#
        )
        try await harness.waitUntil { !harness.store.chat("s1").loading }

        let recovered = harness.store.chat("s1")
        #expect(!recovered.matchesCompletedRun(runID))
        #expect(recovered.run?.id == runID)
        #expect(recovered.run?.text == "Partial")

        harness.emitChat(session: "s1", runId: runID, seq: 1, state: "delta", deltaText: " more")
        try await harness.waitUntil { harness.store.chat("s1").run?.text == "Partial more" }

        let finalJSON =
            #"{"role":"assistant","id":"a-live","runId":"\#(runID)","stopReason":"stop","#
            + #""content":[{"type":"text","text":"Partial more"}]}"#
        harness.emitChat(session: "s1", runId: runID, seq: 2, state: "final", messageJSON: finalJSON)
        let postFinal = try await harness.nextRequest(method: "chat.history")
        #expect(harness.store.chat("s1").run == nil)
        #expect(harness.store.chat("s1").matchesCompletedRun(runID))
        harness.replyJSON(
            id: postFinal.id, payload: #"{"kind":"delta","messages":[\#(finalJSON)],"deltaCursor":"d2"}"#
        )
        try await harness.waitUntil { !harness.store.chat("s1").loading }
    }

    @Test(.timeLimit(.minutes(1))) func assistantOnlyRecoveryPreservesPromptThroughRetryAndEcho() async throws {
        try await StoreHarness.withConnected { harness in
            let draftID = try await recoverAssistantOnlyTurn(harness: harness)
            let runID = draftID.uuidString
            let expectedIDs = ["msg:m-old#1", "local:\(runID):user", "local:\(runID):assistant"]
            #expect(harness.store.chat("s1").localTurns.count == 1)
            #expect(timeline(harness.store.chat("s1")).map(\.id) == expectedIDs)

            // Unchanged retry must preserve the local user overlay while keyed user echo is still missing.
            let retryOutcome = try await harness.store.send(text: "Prompt", images: [], id: draftID, to: "s1")
            #expect(retryOutcome == .accepted)
            let afterRetry = harness.store.chat("s1")
            #expect(afterRetry.run == nil && !afterRetry.sending)
            #expect(afterRetry.localTurns.count == 1)
            #expect(afterRetry.localTurns.first?.state == .accepted)
            #expect(timeline(afterRetry).map(\.id) == expectedIDs)

            // Delayed keyed user echo releases overlay and keeps real user row before assistant.
            let refreshTask = Task { await harness.store.refreshHistory("s1") }
            let echoReq = try await harness.nextRequest(method: "chat.history")
            let delayedUser =
                #"{"role":"user","id":"m-user","idempotencyKey":"\#(runID):user","#
                + #""content":[{"type":"text","text":"Prompt"}]}"#
            harness.replyJSON(
                id: echoReq.id, payload: #"{"kind":"delta","messages":[\#(delayedUser)],"deltaCursor":"d2"}"#
            )
            await refreshTask.value
            #expect(harness.store.chat("s1").localTurns.isEmpty)
            let afterEcho = timeline(harness.store.chat("s1"))
            #expect(afterEcho.map(\.id) == expectedIDs)
            if case .user(_, let msg) = afterEcho[1] {
                #expect(msg.id == "m-user")
            } else {
                Issue.record("Expected real user message at index 1")
            }
        }
    }

    private func recoverAssistantOnlyTurn(harness: StoreHarness) async throws -> UUID {
        let openTask = Task { await harness.store.open("s1") }
        let initReq = try await harness.nextRequest(method: "chat.history")
        let older = #"{"role":"assistant","id":"m-old","content":[{"type":"text","text":"Older"}]}"#
        harness.replyJSON(id: initReq.id, payload: #"{"messages":[\#(older)],"deltaCursor":"d0"}"#)
        await openTask.value

        let draftID = UUID()
        let runID = draftID.uuidString
        let sendTask = Task {
            try await harness.store.send(text: "Prompt", images: [], id: draftID, to: "s1")
        }
        _ = try await harness.nextRequest(method: "chat.send")
        sendTask.cancel()
        _ = try await sendTask.value

        let assistantOnly =
            #"{"role":"assistant","id":"m-fin","runId":"\#(runID)","stopReason":"stop","#
            + #""content":[{"type":"text","text":"Answer"}]}"#
        let deltaReq = try await harness.nextRequest(method: "chat.history")
        harness.replyJSON(
            id: deltaReq.id, payload: #"{"kind":"delta","messages":[\#(assistantOnly)],"deltaCursor":"d1"}"#
        )
        let tailReq = try await harness.nextRequest(method: "chat.history")
        harness.replyJSON(
            id: tailReq.id, payload: #"{"messages":[\#(older),\#(assistantOnly)],"hasMore":false}"#
        )
        try await harness.waitUntil { !harness.store.chat("s1").loading }
        return draftID
    }

    @Test(.timeLimit(.minutes(1))) func retryPreDispatchRollbackRestoresPriorAmbiguousTurn() async throws {
        try await StoreHarness.withConnected { harness in
            let draftID = UUID()
            let runID = draftID.uuidString
            var prior = LocalUserTurn(draftID: runID, text: "Retry me", imagePreviews: [])
            prior.state = .ambiguous
            var chat = harness.store.chat("s1")
            chat.upsertLocalTurn(prior)
            harness.store.chats["s1"] = chat

            // Empty image data triggers a pre-dispatch encoding failure before gateway.sendTracked.
            let badImage = DraftImage(data: Data(), origin: .file)
            await #expect(throws: Error.self) {
                try await harness.store.send(text: "Retry me", images: [badImage], id: draftID, to: "s1")
            }
            let restored = harness.store.chat("s1").localTurns
            #expect(restored == [prior])

            // If a proven terminal arrived before rollback, preserve the prompt as .accepted and keep it completed.
            var completedChat = harness.store.chat("s1")
            let retryAttempt = UUID()
            completedChat.upsertLocalTurn(
                LocalUserTurn(draftID: runID, attemptID: retryAttempt, text: "Retry me", imagePreviews: [])
            )
            completedChat.messages.append(
                ChatMessage(
                    role: "assistant", id: "a-term", content: [.text("Done")], runId: runID, stopReason: "stop"
                )
            )
            completedChat.restoreAmbiguousLocalTurn(prior, replacingAttempt: retryAttempt)
            #expect(completedChat.matchesCompletedRun(runID))
            #expect(completedChat.localTurns.count == 1)
            #expect(completedChat.localTurns.first?.state == .accepted)
            #expect(completedChat.localTurns.first?.text == "Retry me")
            harness.store.chats["s1"] = completedChat

            let retryOutcome = try await harness.store.send(text: "Retry me", images: [], id: draftID, to: "s1")
            #expect(retryOutcome == .accepted)
            #expect(harness.store.chat("s1").localTurns.first?.state == .accepted)
        }
    }

    @Test func restoreAmbiguousLocalTurnPreservesLearnedAliasAndPlacement() {
        var aliasedChat = Chat()
        let aliasDraft = "draft-alias"
        var aliasPrior = LocalUserTurn(draftID: aliasDraft, text: "Aliased prompt", imagePreviews: [])
        aliasPrior.state = .ambiguous
        aliasedChat.upsertLocalTurn(aliasPrior)
        let aliasAttempt = UUID()
        aliasedChat.upsertLocalTurn(
            LocalUserTurn(draftID: aliasDraft, attemptID: aliasAttempt, text: "Aliased prompt", imagePreviews: [])
        )
        aliasedChat.confirmLocalTurnAlias("srv-alias", for: aliasDraft)
        aliasedChat.messages = [
            ChatMessage(
                role: "assistant", id: "a-alias", content: [.text("Done")], runId: "srv-alias", stopReason: "stop"
            ),
            ChatMessage(role: "user", id: "u-later", content: [.text("Later")])
        ]
        aliasedChat.restoreAmbiguousLocalTurn(aliasPrior, replacingAttempt: aliasAttempt)
        #expect(aliasedChat.localTurns.first?.state == .accepted)
        #expect(aliasedChat.localTurns.first?.confirmedRunID == "srv-alias")
        #expect(
            timeline(aliasedChat).map(\.id)
                == ["local:\(aliasDraft):user", "local:\(aliasDraft):assistant", "msg:u-later#1"]
        )
    }

    @Test func pendingFinalPlacesAfterLegacyWorkWithinMatchedPrompt() {
        let user1 = ChatMessage(role: "user", id: "u1", content: [.text("First")], idempotencyKey: "r1:user")
        let work1 = ChatMessage(role: "assistant", id: "w1", content: [.thinking("Working")], stopReason: "toolUse")
        let user2 = ChatMessage(role: "user", id: "u2", content: [.text("Second")], idempotencyKey: "r2:user")
        let final1 = ChatMessage(role: "assistant", id: "f1", content: [.text("Done")], runId: "r1", stopReason: "stop")
        var reply = StreamingReply(id: "r1")
        reply.text = "Done"
        reply.endState = .final
        reply.finalMessage = final1
        let pending = PendingReply(reply: reply, anchorMessageID: "w1")
        let items = ChatTimelineBuilder.build(
            messages: [user1, work1, user2], activeRun: nil, finishedReplies: [pending]
        )
        #expect(items.map(\.id) == ["msg:u1#1", "msg:w1#1", "run:r1", "msg:u2#1"])
    }

    @Test func unstoppedDeltaProseRequiresAuthoritativeTailForCompletion() {
        var chat = Chat()
        let runID = "ambig-unstopped"
        var prior = LocalUserTurn(draftID: runID, text: "Still running", imagePreviews: [])
        prior.state = .ambiguous
        chat.upsertLocalTurn(prior)

        let unstopped = ChatMessage(
            role: "assistant", id: "a-part", content: [.text("Partial prose")], runId: runID
        )
        chat.applyHistory(
            ChatHistory(
                messages: [unstopped], kind: "delta", deltaCursor: "d1", olderCursor: nil,
                hasMore: nil, windowReset: nil, nextOffset: nil, inFlightRun: nil
            )
        )
        #expect(!chat.matchesCompletedRun(runID))
        #expect(!chat.hasProvenTerminal(for: runID))

        let retryAttempt = UUID()
        chat.upsertLocalTurn(
            LocalUserTurn(draftID: runID, attemptID: retryAttempt, text: "Still running", imagePreviews: []))
        chat.restoreAmbiguousLocalTurn(prior, replacingAttempt: retryAttempt)
        #expect(!chat.matchesCompletedRun(runID))
        #expect(chat.localTurns.first?.state == .ambiguous)

        chat.reconcileRun(ChatHistory.ActiveRun(runId: runID, text: "Partial prose", sessionAbortable: true))
        #expect(chat.run?.id == runID)

        // Authoritative legacy tail without stopReason still records completion once run is no longer active.
        chat.run = nil
        chat.applyHistory(
            ChatHistory(
                messages: [unstopped], kind: nil, deltaCursor: nil, olderCursor: nil,
                hasMore: false, windowReset: nil, nextOffset: nil, inFlightRun: nil
            )
        )
        #expect(chat.matchesCompletedRun(runID))
    }

    @Test func activeRunPausesLocalTurnExpiryUntilCompletion() {
        var chat = Chat()
        let runID = "active-keyless"
        var local = LocalUserTurn(draftID: runID, text: "Keep prompt", imagePreviews: [])
        local.state = .accepted
        chat.upsertLocalTurn(local)
        chat.messages = [
            ChatMessage(role: "assistant", id: "a-step", content: [.text("Working")], runId: runID)
        ]

        for _ in 0..<4 {
            chat.reconcileLocalTurns(authoritativeTail: true, inFlightRunID: runID)
        }
        #expect(chat.localTurns.count == 1)
        #expect(chat.localTurns.first?.unmatchedAuthoritativeTails == 0)

        chat.reconcileLocalTurns(authoritativeTail: true, inFlightRunID: nil)
        chat.reconcileLocalTurns(authoritativeTail: true, inFlightRunID: nil)
        #expect(chat.localTurns.count == 1)
        #expect(chat.localTurns.first?.unmatchedAuthoritativeTails == 2)

        chat.reconcileLocalTurns(authoritativeTail: true, inFlightRunID: nil)
        #expect(chat.localTurns.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func unstoppedDeltaRowAbsentFromAuthTailDoesNotCompleteRun() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: initReq.id, payload: #"{"messages":[],"deltaCursor":"d0"}"#)
            await openTask.value

            let draftID = UUID()
            let runID = draftID.uuidString
            let sendTask = Task {
                try await harness.store.send(text: "Keep waiting", images: [], id: draftID, to: "s1")
            }
            _ = try await harness.nextRequest(method: "chat.send")
            sendTask.cancel()
            _ = try await sendTask.value

            // Delta includes an unstopped prose row, while authTail omits it and reports no inFlightRun.
            let unstopped =
                #"{"role":"assistant","id":"a-unstopped","runId":"\#(runID)","#
                + #""content":[{"type":"text","text":"Partial"}]}"#
            let deltaReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(
                id: deltaReq.id,
                payload: #"{"kind":"delta","messages":[\#(unstopped)],"deltaCursor":"d1"}"#
            )
            let tailReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: tailReq.id, payload: #"{"messages":[],"hasMore":false}"#)
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(!harness.store.chat("s1").matchesCompletedRun(runID))

            // Delayed final event for the run is NOT suppressed as already completed.
            let finalJSON =
                #"{"role":"assistant","id":"a-final","runId":"\#(runID)","stopReason":"stop","#
                + #""content":[{"type":"text","text":"Complete"}]}"#
            harness.emitChat(session: "s1", runId: runID, seq: 1, state: "final", messageJSON: finalJSON)
            let postFinal = try await harness.nextRequest(method: "chat.history")
            #expect(harness.store.chat("s1").matchesCompletedRun(runID))
            harness.replyJSON(
                id: postFinal.id, payload: #"{"kind":"delta","messages":[\#(finalJSON)],"deltaCursor":"d2"}"#
            )
            let postTail = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: postTail.id, payload: #"{"messages":[\#(finalJSON)],"hasMore":false}"#)
            try await harness.waitUntil { !harness.store.chat("s1").loading }
        }
    }

    @Test func aliasedSyntheticAndLateEchoedUsersComputeWorkedDurationWithoutLeaking() throws {
        let tool = ChatMessage(
            role: "assistant", id: "t1", content: [.tool(kind: .call, callID: "c1", name: "ls", detail: ".")],
            runId: "srv", stopReason: "toolUse"
        )
        let final = ChatMessage(
            role: "assistant", id: "f1", content: [.text("Done")],
            runId: "srv", recordTimestampMs: 4_000, stopReason: "stop"
        )
        let otherTool = ChatMessage(
            role: "assistant", id: "t2", content: [.tool(kind: .call, callID: "c2", name: "pwd", detail: nil)],
            runId: "other", stopReason: "toolUse"
        )
        let otherFinal = ChatMessage(
            role: "assistant", id: "f2", content: [.text("Other")],
            runId: "other", recordTimestampMs: 9_000, stopReason: "stop"
        )
        let localTurn = LocalUserTurn(draftID: "d", text: "Prompt", imagePreviews: [], createdAtMs: 1_000)

        var syntheticChat = Chat()
        syntheticChat.upsertLocalTurn(localTurn)
        syntheticChat.confirmLocalTurnAlias("srv", for: "d")
        syntheticChat.messages = [tool, final]
        let syntheticItems = timeline(syntheticChat)
        #expect(syntheticItems.map(\.id) == ["local:d:user", "local:d:assistant"])
        #expect(try requireTurn(syntheticItems.last).summaryLabel == "Worked for 3s")

        var echoedChat = Chat()
        echoedChat.upsertLocalTurn(localTurn)
        echoedChat.confirmLocalTurnAlias("srv", for: "d")
        let lateEcho = ChatMessage(
            role: "user", id: "u-echo", content: [.text("Prompt")], timestamp: 1_000, idempotencyKey: "d:user"
        )
        echoedChat.messages = [tool, final, lateEcho, otherTool, otherFinal]
        let echoedItems = timeline(echoedChat)
        #expect(echoedItems.map(\.id) == ["local:d:user", "local:d:assistant", "run:other"])
        #expect(try requireTurn(echoedItems[1]).summaryLabel == "Worked for 3s")
        #expect(try requireTurn(echoedItems[2]).summaryLabel == "Used 1 tool")

        let missingItems = ChatTimelineBuilder.build(messages: [tool, final])
        #expect(try requireTurn(missingItems.first).summaryLabel == "Used 1 tool")
    }

    private func requireTurn(_ item: ChatTimelineItem?) throws -> AssistantTurn {
        guard case .assistantTurn(let turn) = item else { throw GatewayError.invalidResponse }
        return turn
    }

    private func timeline(_ chat: Chat) -> [ChatTimelineItem] {
        ChatTimelineBuilder.build(
            messages: chat.messages, activeRun: chat.run, finishedReplies: chat.finishedReplies,
            localTurns: chat.localTurns, localTurnIdentities: chat.localTurnIdentities
        )
    }
}
