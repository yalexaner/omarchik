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
            try await sendTask.value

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
            try await sendTask.value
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
}
