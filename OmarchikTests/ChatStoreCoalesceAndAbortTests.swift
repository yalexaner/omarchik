import Foundation
import Testing

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct ChatStoreCoalesceAndAbortTests {
    @Test(.timeLimit(.minutes(1))) func pullRefreshCoalescesWithBlockedTerminalRefresh() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            let msg =
                #"{"role":"assistant","id":"m1","idempotencyKey":"r1","content":[{"type":"text","text":"Final"}]}"#
            harness.emitChat(session: "s1", runId: "r1", seq: 1, state: "final", messageJSON: msg)
            let terminalReq = try await harness.nextRequest(method: "chat.history")

            // Pull-to-refresh while terminal refresh is blocked: must NOT launch a second parallel RPC.
            let pullTask = Task { await harness.store.refreshChat("s1") }
            try await harness.waitUntil { harness.store.pendingRefreshIntents["s1"]?.reconcileRun == true }
            #expect(harness.historyRequestCount == 2)

            // Deliver first terminal response, then fail trailing pull: first response must remain delivered.
            harness.replyHistory(id: terminalReq.id, messages: "[\(msg)]")
            let trailingReq = try await harness.nextRequest(method: "chat.history")
            harness.replyError(id: trailingReq.id)
            await pullTask.value

            #expect(harness.store.chat("s1").messages.map(\.id) == ["m1"])
            #expect(harness.store.chat("s1").finishedReplies.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1))) func sessionsRefreshCoalescesRepeatedIntentsWhileInFlight() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value
            let baselineSessions = harness.sessionsListCount
            let baselineScheduled = harness.store.scheduledSessionsRefreshCount

            // First scheduleRefresh starts history without sessions; while in-flight, merge true then false.
            harness.store.scheduleRefresh("s1", includeSessions: false, reconcileRun: false)
            let firstHist = try await harness.nextRequest(method: "chat.history")
            harness.store.scheduleRefresh("s1", includeSessions: true, reconcileRun: true)
            harness.store.scheduleRefresh("s1", includeSessions: false, reconcileRun: false)
            #expect(harness.store.pendingRefreshIntents["s1"]?.includeSessions == true)
            #expect(harness.store.pendingRefreshIntents["s1"]?.reconcileRun == true)
            #expect(harness.store.scheduledSessionsRefreshCount == baselineScheduled)
            #expect(harness.sessionsListCount == baselineSessions)

            // Finish first history; trailing batch runs with merged includeSessions == true once.
            harness.replyHistory(id: firstHist.id, messages: "[]")
            let trailingHist = try await harness.nextRequest(method: "chat.history")
            let trailingSessions = try await harness.nextRequest(method: "sessions.list")
            harness.replyHistory(id: trailingHist.id, messages: "[]")
            harness.replyJSON(id: trailingSessions.id, payload: #"{"sessions":[{"key":"s1"}]}"#)
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.store.scheduledSessionsRefreshCount == baselineScheduled + 1)
            #expect(harness.sessionsListCount == baselineSessions + 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func completedRunRejectsBothAliasesInBothDirections() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            // Direction 1: ACK changes L1 -> S1, final(S1), then delayed delta(L1) must not recreate run.
            let draft1 = UUID()
            let send1 = Task { try await harness.store.send(text: "One", images: [], id: draft1, to: "s1") }
            let req1 = try await harness.nextRequest(method: "chat.send")
            harness.replyJSON(id: req1.id, payload: #"{"runId":"S1"}"#)
            _ = try await send1.value
            let postSend1 = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: postSend1.id, messages: "[]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }

            let msg1 = #"{"role":"assistant","id":"m1","idempotencyKey":"S1","content":[{"type":"text","text":"OK"}]}"#
            harness.emitChat(session: "s1", runId: "S1", seq: 1, state: "final", messageJSON: msg1)
            let term1 = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: term1.id, messages: "[\(msg1)]")
            try await harness.waitUntil { harness.store.chat("s1").finishedReplies.isEmpty }

            harness.store.chats["s-sync"] = Chat(run: StreamingReply(id: "r-sync"))
            harness.emitChat(session: "s1", runId: draft1.uuidString, seq: 2, state: "delta", deltaText: "late")
            harness.emitChat(session: "s-sync", runId: "r-sync", seq: 1, state: "delta", deltaText: "ok")
            try await harness.waitUntil { harness.store.chat("s-sync").run?.text == "ok" }
            #expect(harness.store.chat("s1").run == nil)

            // Direction 2: final(L2) before ACK returns S2, then history active(S2) must not resurrect run.
            let draft2 = UUID()
            let send2 = Task { try await harness.store.send(text: "Two", images: [], id: draft2, to: "s1") }
            let req2 = try await harness.nextRequest(method: "chat.send")
            let msg2 = #"{"role":"assistant","id":"m2","content":[{"type":"text","text":"Two"}]}"#
            harness.emitChat(session: "s1", runId: draft2.uuidString, seq: 1, state: "final", messageJSON: msg2)
            let term2 = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: req2.id, payload: #"{"runId":"S2"}"#)
            _ = try await send2.value
            harness.replyHistory(
                id: term2.id, messages: "[\(msg1),\(msg2)]",
                inFlightRun: #"{"runId":"S2","text":"ghost","sessionAbortable":false}"#
            )
            let trailing2 = try await harness.nextRequest(method: "chat.history")
            #expect(harness.store.chat("s1").run == nil)
            harness.replyHistory(
                id: trailing2.id, messages: "[\(msg1),\(msg2)]",
                inFlightRun: #"{"runId":"S2","text":"ghost","sessionAbortable":false}"#
            )
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.store.chat("s1").run == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func abortRoutesChatVsSessionsAndHandlesNotAbortedAndError() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            // Active run with sessionAbortable == false routes to chat.abort; aborted == false triggers refresh.
            harness.emitChat(session: "s1", runId: "r-chat", seq: 1, state: "delta", deltaText: "hi")
            try await harness.waitUntil { harness.store.chat("s1").run?.id == "r-chat" }
            let abort1 = Task { await harness.store.abort(session: "s1") }
            let abortReq1 = try await harness.nextRequest(method: "chat.abort")
            harness.replyJSON(id: abortReq1.id, payload: #"{"aborted":false}"#)
            await abort1.value
            let refreshAfterIdle = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(
                id: refreshAfterIdle.id, messages: "[]",
                inFlightRun: #"{"runId":"r-sess","text":"restored","sessionAbortable":true}"#
            )
            try await harness.waitUntil { harness.store.chat("s1").run?.sessionAbortable == true }

            // Active run with sessionAbortable == true routes to sessions.abort; error surfaces chat.error.
            let abort2 = Task { await harness.store.abort(session: "s1") }
            let abortReq2 = try await harness.nextRequest(method: "sessions.abort")
            harness.replyError(id: abortReq2.id, code: "REJECTED")
            await abort2.value
            #expect(harness.store.chat("s1").stopping == false)
            #expect(harness.store.chat("s1").abortError != nil)
            #expect(harness.store.chat("s1").displayedError != nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func trailingFinalAndNoticeSessionMessageRefreshSafely() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            let replyJSON = """
                {"role":"assistant","id":"m9","stopReason":"stop","__openclaw":{"runId":"r1"},
                "content":[{"type":"text","text":"Answer"}]}
                """
            let noticeJSON = """
                {"role":"assistant","id":"m10","provider":"openclaw","model":"delivery-mirror","stopReason":"stop",
                "openclawDeliveryMirror":{"kind":"model-fallback","fromModel":"A","toModel":"B","reason":"auth"},
                "__openclaw":{"runId":"r1"},"content":[{"type":"text","text":"Model switched from A to B (auth)."}]}
                """
            harness.emitChat(session: "s1", runId: "r1", seq: 1, state: "final", messageJSON: replyJSON)
            let firstTerminal = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: firstTerminal.id, messages: "[\(replyJSON)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            let countAfterFirst = harness.historyRequestCount

            // Trailing final for completed run triggers at most one coalesced refresh.
            harness.emitChat(session: "s1", runId: "r1", seq: 2, state: "final")
            let trailingReq = try await harness.nextRequest(method: "chat.history")
            harness.emitChat(session: "s1", runId: "r1", seq: 3, state: "final")
            harness.replyHistory(id: trailingReq.id, messages: "[\(replyJSON),\(noticeJSON)]")
            try await harness.waitUntil {
                harness.store.chat("s1").messages.count == 2 && !harness.store.chat("s1").loading
            }
            #expect(harness.historyRequestCount == countAfterFirst + 1)

            // Malformed session.message fails closed without dropping the WebSocket; non-notice does not refresh.
            harness.currentSocket.emit(#"{"type":"event","event":"session.message","payload":{"bad":true}}"#)
            harness.currentSocket.emit(
                #"{"type":"event","event":"session.message","payload":{"sessionKey":"s1","message":\#(replyJSON)}}"#
            )
            // Operational session.message with `key` envelope triggers refresh on the still-live socket.
            harness.currentSocket.emit(
                #"{"type":"event","event":"session.message","payload":{"key":"s1","message":\#(noticeJSON)}}"#
            )
            let sessionMsgReq = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: sessionMsgReq.id, messages: "[\(replyJSON),\(noticeJSON)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.historyRequestCount == countAfterFirst + 2)
            #expect(harness.store.connectionState == .connected)

            harness.store.resetChats()
            #expect(harness.store.trailingFinalRefreshedRuns.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1))) func operationalNoticeEventsRefreshWithoutCorruptingRuns() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            let noticeJSON = """
                {"role":"assistant","id":"n-standalone","provider":"openclaw","model":"delivery-mirror",
                "stopReason":"stop","openclawDeliveryMirror":{"kind":"model-fallback","fromModel":"A","toModel":"B"},
                "__openclaw":{"runId":"r-notice"},"content":[{"type":"text","text":"Switched."}]}
                """
            let countBefore = harness.historyRequestCount
            // Standalone notice on a distinct runId refreshes once without creating a finishedReply or completing run.
            harness.emitChat(session: "s1", runId: "r-notice", seq: 1, state: "final", messageJSON: noticeJSON)
            let noticeReq = try await harness.nextRequest(method: "chat.history")
            harness.emitChat(session: "s1", runId: "r-notice", seq: 2, state: "final", messageJSON: noticeJSON)
            harness.replyHistory(id: noticeReq.id, messages: "[\(noticeJSON)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.historyRequestCount == countBefore + 1)
            #expect(harness.store.chat("s1").run == nil)
            #expect(harness.store.chat("s1").finishedReplies.isEmpty)
            #expect(!harness.store.chat("s1").matchesCompletedRun("r-notice"))

            // Mid-run notice on an active runId refreshes without terminating the run or dropping later deltas/final.
            harness.emitChat(session: "s1", runId: "r-live", seq: 1, state: "delta", deltaText: "Part 1")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Part 1" }
            let retryNoticeJSON = """
                {"role":"assistant","id":"n-retry","provider":"openclaw","model":"delivery-mirror","stopReason":"stop",
                "openclawDeliveryMirror":{"kind":"model-fallback","phase":"retry"},
                "__openclaw":{"runId":"r-live"},"content":[{"type":"text","text":"Retrying."}]}
                """
            harness.emitChat(session: "s1", runId: "r-live", seq: 2, state: "final", messageJSON: retryNoticeJSON)
            let midReq = try await harness.nextRequest(method: "chat.history")
            #expect(harness.store.chat("s1").run?.id == "r-live")
            #expect(harness.store.chat("s1").finishedReplies.isEmpty)
            #expect(!harness.store.chat("s1").matchesCompletedRun("r-live"))
            harness.replyHistory(id: midReq.id, messages: "[\(noticeJSON),\(retryNoticeJSON)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }

            let finalJSON = """
                {"role":"assistant","id":"m-final","stopReason":"stop","__openclaw":{"runId":"r-live"},
                "content":[{"type":"text","text":"Part 1 + 2"}]}
                """
            harness.emitChat(session: "s1", runId: "r-live", seq: 3, state: "delta", deltaText: " + 2")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Part 1 + 2" }
            harness.emitChat(session: "s1", runId: "r-live", seq: 4, state: "final", messageJSON: finalJSON)
            let doneReq = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: doneReq.id, messages: "[\(noticeJSON),\(retryNoticeJSON),\(finalJSON)]")
            try await harness.waitUntil {
                harness.store.chat("s1").finishedReplies.isEmpty && !harness.store.chat("s1").loading
            }
            #expect(harness.store.chat("s1").matchesCompletedRun("r-live"))
        }
    }

    @Test(.timeLimit(.minutes(1))) func noticeRefreshIsIndependentOfTrailingFinalAndDistinctNoticeIDs() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: initial.id, messages: "[]")
            await openTask.value

            let replyJSON = """
                {"role":"assistant","id":"m1","stopReason":"stop","__openclaw":{"runId":"r1"},
                "content":[{"type":"text","text":"Done"}]}
                """
            let notice1JSON = """
                {"role":"assistant","id":"n1","provider":"openclaw","model":"delivery-mirror","stopReason":"stop",
                "openclawDeliveryMirror":{"kind":"model-fallback","phase":"retry"},
                "__openclaw":{"runId":"r1"},"content":[{"type":"text","text":"Fallback retry."}]}
                """
            let notice2JSON = """
                {"role":"assistant","id":"n2","provider":"openclaw","model":"delivery-mirror","stopReason":"stop",
                "openclawDeliveryMirror":{"kind":"model-fallback","phase":"restored"},
                "__openclaw":{"runId":"r1"},"content":[{"type":"text","text":"Fallback restored."}]}
                """

            harness.emitChat(session: "s1", runId: "r1", seq: 1, state: "final", messageJSON: replyJSON)
            let termReq = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: termReq.id, messages: "[\(replyJSON)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            let countBase = harness.historyRequestCount

            // 1) Trailing final consumes trailingFinalRefreshedRuns for r1.
            harness.emitChat(session: "s1", runId: "r1", seq: 2, state: "final")
            let trailingReq = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: trailingReq.id, messages: "[\(replyJSON)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.historyRequestCount == countBase + 1)

            // 2) Subsequent operational notice n1 on the same runId still refreshes; duplicate n1 is deduplicated.
            harness.emitChat(session: "s1", runId: "r1", seq: 3, state: "final", messageJSON: notice1JSON)
            let notice1Req = try await harness.nextRequest(method: "chat.history")
            harness.emitChat(session: "s1", runId: "r1", seq: 4, state: "final", messageJSON: notice1JSON)
            harness.replyHistory(id: notice1Req.id, messages: "[\(replyJSON),\(notice1JSON)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.historyRequestCount == countBase + 2)

            // 3) Second distinct notice n2 on the same runId also refreshes.
            harness.emitChat(session: "s1", runId: "r1", seq: 5, state: "final", messageJSON: notice2JSON)
            let notice2Req = try await harness.nextRequest(method: "chat.history")
            harness.replyHistory(id: notice2Req.id, messages: "[\(replyJSON),\(notice1JSON),\(notice2JSON)]")
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.historyRequestCount == countBase + 3)

            harness.store.resetChats()
            #expect(harness.store.refreshedNoticeKeys.isEmpty)
        }
    }
}
