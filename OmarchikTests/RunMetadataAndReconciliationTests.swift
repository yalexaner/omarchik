import Foundation
import Testing

@testable import Omarchik

@Suite(.serialized)
struct RunMetadataAndReconciliationTests {
    @Test func chatBlockPreservesKindCallIDAndDetailAcrossJSONRoundTrip() throws {
        let blocks: [ChatBlock] = [
            .tool(kind: .call, callID: "c1", name: "bash", detail: "{\n  \"cmd\" : \"ls\"\n}"),
            .tool(kind: .result, callID: "c1", name: "bash", detail: "file.txt"),
            .thinking("step 1"),
            .text("done")
        ]
        let encoded = try JSONEncoder().encode(blocks)
        let decoded = try JSONDecoder().decode([ChatBlock].self, from: encoded)
        #expect(decoded == blocks)

        let rawToolUse = Data(#"{"type":"tool_use","id":"id-9","name":"read","input":{"path":"a.txt"}}"#.utf8)
        let decodedCall = try JSONDecoder().decode(ChatBlock.self, from: rawToolUse)
        #expect(decodedCall == .tool(kind: .call, callID: "id-9", name: "read", detail: "{\n  \"path\" : \"a.txt\"\n}"))

        let rawToolRes = Data(#"{"type":"tool_result","toolCallId":"id-9","toolName":"read","content":"ok"}"#.utf8)
        let decodedResult = try JSONDecoder().decode(ChatBlock.self, from: rawToolRes)
        #expect(decodedResult == .tool(kind: .result, callID: "id-9", name: "read", detail: "ok"))
    }

    @Test func chatMessageDecodesOpenClawMetadataResilientlyAndRoundTripsFlat() throws {
        // Malformed media field must NOT discard runId or recordTimestampMs.
        let json = """
            {
              "role": "assistant",
              "timestamp": 1700000010000,
              "stopReason": "stop",
              "__openclaw": {
                "id": "m-1",
                "runId": "run-42",
                "recordTimestampMs": 1700000032000,
                "media": "not-an-array"
              },
              "content": [{"type": "text", "text": "Hello"}]
            }
            """
        let msg = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        #expect(msg.id == "m-1")
        #expect(msg.runId == "run-42")
        #expect(msg.recordTimestampMs == 1_700_000_032_000)
        #expect(msg.stopReason == "stop")

        // Flat Codable round-trip preserves all metadata fields.
        let flat = try JSONEncoder().encode(msg)
        let restored = try JSONDecoder().decode(ChatMessage.self, from: flat)
        #expect(restored == msg)
    }

    @Test func missingRoleDefaultsToUnknownAndNestedEnvelopeMergesOuterMetadata() throws {
        let missingRole = try JSONDecoder().decode(
            ChatMessage.self, from: Data(#"{"id":"m0","content":[{"type":"text","text":"hi"}]}"#.utf8)
        )
        #expect(missingRole.role == "unknown")
        #expect(missingRole.isAuthoritativeTerminal(for: .final) == false)

        let nested = """
            {
              "messageId": "outer-id",
              "stopReason": "stop",
              "timestamp": 1700000005000,
              "__openclaw": {"runId": "run-outer", "recordTimestampMs": 1700000009000},
              "message": {
                "role": "assistant",
                "content": [{"type": "text", "text": "Merged"}]
              }
            }
            """
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(nested.utf8))
        #expect(decoded.id == "outer-id")
        #expect(decoded.runId == "run-outer")
        #expect(decoded.recordTimestampMs == 1_700_000_009_000)
        #expect(decoded.stopReason == "stop")
        #expect(decoded.timestamp == 1_700_000_005_000)
    }

    @Test func multiStepFixtureDecodesNestedToolFallbackAndSuppressesHiddenCustom() throws {
        let url = try #require(
            Bundle(for: Step3FixtureAnchor.self).url(forResource: "MultiStepTurn", withExtension: "json")
        )
        let history = try JSONDecoder().decode(ChatHistory.self, from: Data(contentsOf: url))
        let all = try #require(history.messages)
        #expect(all.count == 6)

        let visible = Chat.visible(all)
        #expect(visible.count == 5)
        #expect(visible.contains { $0.id == "c-hidden" } == false)

        let nested = try #require(visible.first { $0.id == "c-nested" })
        #expect(
            nested.content.first
                == .tool(
                    kind: .call, callID: "call-nested-1", name: "geocode",
                    detail: "{\n  \"q\" : \"Fixtureville\"\n}"
                ))

        let toolResult = try #require(visible.first { $0.id == "tr-1" })
        #expect(toolResult.content.first == .tool(kind: .result, callID: "call-1", name: "weather", detail: nil))

        // Generic placeholder when display == true and no nested payload exists.
        let placeholderJSON =
            #"{"role":"custom","id":"c-empty","customType":"openclaw.nested-tool.v1","display":true,"content":[]}"#
        let placeholder = try JSONDecoder().decode(ChatMessage.self, from: Data(placeholderJSON.utf8))
        #expect(placeholder.content == [.tool(kind: .call, callID: nil, name: "Tool activity", detail: nil)])
        #expect(placeholder.isVisibleInTranscript == true)
    }

    @Test func finishedRepliesReconcileOnlyOnAuthoritativeTerminalAndVetoMismatchedRunID() throws {
        var chat = Chat()
        var reply = StreamingReply(id: "run-1")
        reply.text = "Final answer"
        reply.endState = .final
        chat.recordFinishedReply(reply)
        #expect(chat.finishedReplies.count == 1)

        // Intermediate toolUse with matching runId must NOT clear finishedReplies.
        let toolStep = ChatMessage(
            role: "assistant", id: "a1", content: [.text("Checking...")],
            runId: "run-1", stopReason: "toolUse"
        )
        // Explicit mismatched runId MUST veto legacy idempotencyKey fallback.
        let mismatchedRun = ChatMessage(
            role: "assistant", id: "a2", content: [.text("Other run")],
            idempotencyKey: "run-1", runId: "run-2", stopReason: "stop"
        )
        // Unknown stopReason must NOT clear finishedReplies.
        let unknownStop = ChatMessage(
            role: "assistant", id: "a3", content: [.text("Weird")],
            runId: "run-1", stopReason: "mystery"
        )
        chat.messages = [toolStep, mismatchedRun, unknownStop]
        chat.reconcileFinishedReplies()
        #expect(chat.finishedReplies.count == 1)

        // Authoritative stop with matching runId clears it.
        let authoritative = ChatMessage(
            role: "assistant", id: "a4", content: [.text("Final answer")],
            runId: "run-1", stopReason: "stop"
        )
        chat.messages.append(authoritative)
        chat.reconcileFinishedReplies()
        #expect(chat.finishedReplies.isEmpty)
    }

    @Test func finishedRepliesCapAtEightAndHandleEmptyErrorAndAbortedPruning() throws {
        var chat = Chat()
        // Empty error is NOT added to finishedReplies.
        var emptyErr = StreamingReply(id: "err-empty")
        emptyErr.endState = .error
        chat.recordFinishedReply(emptyErr)
        #expect(chat.finishedReplies.isEmpty)

        // Empty aborted IS tracked until an authoritative post-terminal refresh confirms absence.
        var emptyAbort = StreamingReply(id: "abort-empty")
        emptyAbort.endState = .aborted
        chat.recordFinishedReply(emptyAbort)
        #expect(chat.finishedReplies.count == 1)
        chat.reconcileFinishedReplies(
            inFlightRunID: "abort-empty", markRefreshedIDs: ["abort-empty"], authoritativeAbsence: true
        )
        #expect(chat.finishedReplies.count == 1)
        // Non-authoritative calls (alias update / pagination / new terminal) must NOT prune it.
        chat.reconcileFinishedReplies()
        #expect(chat.finishedReplies.count == 1)
        // Authoritative refresh confirming absence prunes it.
        chat.reconcileFinishedReplies(
            inFlightRunID: nil, markRefreshedIDs: ["abort-empty"], authoritativeAbsence: true
        )
        #expect(chat.finishedReplies.isEmpty)

        // FIFO cap of 8 across visible replies, reconciling BEFORE trimming so committed 9th doesn't evict oldest.
        for index in 1...8 {
            var item = StreamingReply(id: "r-\(index)")
            item.text = "Reply \(index)"
            item.endState = .final
            chat.recordFinishedReply(item)
        }
        #expect(chat.finishedReplies.count == 8)
        chat.messages = [
            ChatMessage(role: "assistant", id: "m9", content: [.text("Already in")], runId: "r-9", stopReason: "stop")
        ]
        var committedNinth = StreamingReply(id: "r-9")
        committedNinth.text = "Already in"
        committedNinth.endState = .final
        chat.recordFinishedReply(committedNinth)
        #expect(chat.finishedReplies.count == 8)
        #expect(chat.finishedReplies.first?.reply.id == "r-1")

        // Unmatched 9th DOES evict oldest (r-1).
        var unmatchedNinth = StreamingReply(id: "r-10")
        unmatchedNinth.text = "Unmatched"
        unmatchedNinth.endState = .final
        chat.recordFinishedReply(unmatchedNinth)
        #expect(chat.finishedReplies.count == 8)
        #expect(chat.finishedReplies.first?.reply.id == "r-2")
        #expect(chat.finishedReplies.last?.reply.id == "r-10")
    }

    @Test func nestedEnvelopeWithOuterNestedToolAndEmptyDetailRoundTripsCleanly() throws {
        let json = """
            {
              "customType": "openclaw.nested-tool.v1",
              "display": true,
              "message": {
                "role": "custom",
                "toolCall": { "toolCallId": "tc-1", "name": "lookup", "text": "arg" }
              }
            }
            """
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        #expect(decoded.content == [.tool(kind: .call, callID: "tc-1", name: "lookup", detail: "arg")])
        let roundTripped = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(decoded))
        #expect(roundTripped == decoded)

        // Empty string detail round-trips losslessly as "", while later nonempty fields still win.
        let emptyDetail = ChatBlock.tool(kind: .call, callID: nil, name: "ping", detail: "")
        let roundTrippedEmpty = try JSONDecoder().decode(ChatBlock.self, from: JSONEncoder().encode(emptyDetail))
        #expect(roundTrippedEmpty == emptyDetail)

        let laterContent = try JSONDecoder().decode(
            ChatBlock.self,
            from: Data(#"{"type":"toolCall","name":"ping","arguments":"","content":"actual"}"#.utf8)
        )
        #expect(laterContent == .tool(kind: .call, callID: nil, name: "ping", detail: "actual"))
    }

    @Test func legacyNonAssistantAndToolUseNeverReconcileAndCompletedIDsBoundAt32() throws {
        var chat = Chat()
        var pending = StreamingReply(id: "legacy-1")
        pending.text = "Done"
        pending.endState = .final
        chat.recordFinishedReply(pending)

        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("hi")], idempotencyKey: "legacy-1"),
            ChatMessage(
                role: "assistant", id: "a-tool", content: [.text("working")],
                idempotencyKey: "legacy-1", stopReason: "toolUse"
            ),
            ChatMessage(
                role: "assistant", id: "a-narr",
                content: [.text("calling"), .tool(kind: .call, callID: "c1", name: "sh", detail: nil)],
                idempotencyKey: "legacy-1"
            )
        ]
        chat.reconcileFinishedReplies()
        #expect(chat.finishedReplies.count == 1)

        // Completed run IDs FIFO cap at 32.
        for index in 1...40 {
            chat.markCompleted(id: "done-\(index)")
        }
        #expect(chat.completedRunIDs.count == 32)
        #expect(chat.matchesCompletedRun("done-1") == false)
        #expect(chat.matchesCompletedRun("done-9") == true)
        #expect(chat.matchesCompletedRun("done-40") == true)
    }

    @Test func reconcileRunPreservesCanonicalServerIDWhenLogicalActiveSnapshotArrives() throws {
        var chat = Chat()
        chat.run = StreamingReply(id: "server-S", logicalID: "logical-L")
        let snapshotL = try JSONDecoder().decode(
            ChatHistory.ActiveRun.self,
            from: Data(#"{"runId":"logical-L","text":"from snapshot","sessionAbortable":false}"#.utf8)
        )
        chat.reconcileRun(snapshotL)
        #expect(chat.run?.id == "server-S")
        #expect(chat.run?.logicalID == "logical-L")
        #expect(chat.run?.text == "from snapshot")
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func nonEmptyErrorPartialSurvivesLaterSendAndPaginationReconciles() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let initial = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: initial.id, payload: #"{"messages":[],"hasMore":true,"nextOffset":1}"#)
            await openTask.value

            // Non-empty error partial is recorded.
            harness.emitChat(session: "s1", runId: "r-err", seq: 1, state: "delta", deltaText: "Partial output")
            harness.emitChat(session: "s1", runId: "r-err", seq: 2, state: "error")
            let errHist = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: errHist.id, payload: #"{"messages":[],"hasMore":true,"nextOffset":1}"#)
            try await harness.waitUntil {
                harness.store.chat("s1").finishedReplies.count == 1 && !harness.store.chat("s1").loading
            }
            #expect(harness.store.chat("s1").finishedReplies.first?.reply.id == "r-err")
            #expect(harness.store.chat("s1").finishedReplies.first?.reply.text == "Partial output")

            // Subsequent send (beginRun) must preserve the non-empty partial.
            let draft = UUID()
            let sendTask = Task { try await harness.store.send(text: "Next", images: [], id: draft, to: "s1") }
            let sendReq = try await harness.nextRequest(method: "chat.send")
            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"r-next"}"#)
            _ = try await sendTask.value
            let postSend = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: postSend.id, payload: #"{"messages":[],"hasMore":true,"nextOffset":1}"#)
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.store.chat("s1").finishedReplies.count == 1)
            #expect(harness.store.chat("s1").finishedReplies.first?.reply.id == "r-err")
            #expect(harness.store.chat("s1").finishedReplies.first?.reply.text == "Partial output")

            // Pagination prepend restoring the authoritative error message reconciles finishedReplies.
            let olderTask = Task { await harness.store.loadOlderMessages("s1") }
            let olderReq = try await harness.nextRequest(method: "chat.history")
            let committed = """
                {"role":"assistant","id":"m-err","stopReason":"error",
                "__openclaw":{"runId":"r-err"},"content":[{"type":"text","text":"Partial output"}]}
                """
            harness.replyJSON(id: olderReq.id, payload: #"{"messages":[\#(committed)],"hasMore":false}"#)
            await olderTask.value
            #expect(harness.store.chat("s1").finishedReplies.isEmpty)
        }
    }

    @Test func reconcileRunPreservesActiveBWhenStaleCompletedActiveAArrives() throws {
        var chat = Chat()
        chat.markCompleted(id: "run-A")
        chat.run = StreamingReply(id: "run-B")
        chat.run?.text = "streaming B"

        let staleA = try JSONDecoder().decode(
            ChatHistory.ActiveRun.self,
            from: Data(#"{"runId":"run-A","text":"stale A","sessionAbortable":false}"#.utf8)
        )
        chat.reconcileRun(staleA)
        #expect(chat.run?.id == "run-B")
        #expect(chat.run?.text == "streaming B")

        // Late confirmed alias updates pending reply and clears against committed history.
        var pending = StreamingReply(id: "logical-C", logicalID: "logical-C")
        pending.text = "Done C"
        pending.endState = .final
        chat.recordFinishedReply(pending)
        chat.messages = [
            ChatMessage(role: "assistant", id: "mc", content: [.text("Done C")], runId: "server-C", stopReason: "stop")
        ]
        chat.recordCompletedAlias("server-C", for: "logical-C")
        #expect(chat.finishedReplies.isEmpty)
    }

    @Test func nullToolFieldFallsThroughAndNestedMessageInheritsOuterRole() throws {
        let blockJSON = #"{"type":"toolCall","id":"c1","name":"search","arguments":null,"text":"actual"}"#
        let block = try JSONDecoder().decode(ChatBlock.self, from: Data(blockJSON.utf8))
        #expect(block == .tool(kind: .call, callID: "c1", name: "search", detail: "actual"))

        let nestedJSON = #"{"role":"assistant","message":{"id":"m1","content":"Done"}}"#
        let msg = try JSONDecoder().decode(ChatMessage.self, from: Data(nestedJSON.utf8))
        #expect(msg.role == "assistant")
        #expect(msg.id == "m1")
        #expect(msg.content == [.text("Done")])

        // Blank inner text and inner display:true placeholder do not shadow real outer toolCall.
        let nestedToolJSON = """
            {"role":"custom","customType":"openclaw.nested-tool.v1","display":true,
            "toolCall":{"id":"c9","name":"lookup","text":"q"},
            "message":{"customType":"openclaw.nested-tool.v1","display":true,"content":" "}}
            """
        let nestedTool = try JSONDecoder().decode(ChatMessage.self, from: Data(nestedToolJSON.utf8))
        #expect(nestedTool.content == [.tool(kind: .call, callID: "c9", name: "lookup", detail: "q")])

        // stopReason == "length" is authoritative for .final only when visible prose/image without tools.
        let lengthFinal = ChatMessage(role: "assistant", id: "l1", content: [.text("Partial")], stopReason: "length")
        let emptyLength = ChatMessage(role: "assistant", id: "l2", content: [.thinking("hmm")], stopReason: "length")
        #expect(lengthFinal.isAuthoritativeTerminal(for: .final) == true)
        #expect(emptyLength.isAuthoritativeTerminal(for: .final) == false)

        // Outer __openclaw.runId beats inner plain runId; wrapper media does not suppress nested tool fallback.
        let metaWinsJSON = """
            {"__openclaw":{"runId":"meta-B","media":[{"kind":"image","url":"media://inbound/a.jpg"}]},
            "role":"custom","customType":"openclaw.nested-tool.v1","display":true,
            "toolCall":{"id":"c10","name":"read","text":"f"},
            "message":{"runId":"plain-A","content":""}}
            """
        let metaWins = try JSONDecoder().decode(ChatMessage.self, from: Data(metaWinsJSON.utf8))
        #expect(metaWins.runId == "meta-B")
        #expect(metaWins.content.contains(.tool(kind: .call, callID: "c10", name: "read", detail: "f")))
        #expect(metaWins.content.contains(.remoteImage("media://inbound/a.jpg")))
    }
}

private final class Step3FixtureAnchor: NSObject {}
