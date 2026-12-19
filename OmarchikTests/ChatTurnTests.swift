import Foundation
import Testing

@testable import Omarchik

struct ChatTurnTests {
    @Test func multiStepFixtureFoldsIntoOneTurnWithExactDurationAndStripsWhitespaceThinking() throws {
        let url = try #require(
            Bundle(for: TurnFixtureAnchor.self).url(forResource: "MultiStepTurn", withExtension: "json")
        )
        let history = try JSONDecoder().decode(ChatHistory.self, from: Data(contentsOf: url))
        let items = ChatTimelineBuilder.build(messages: history.messages ?? [])
        #expect(items.count == 2)
        guard case .user(let userID, _) = items[0], case .assistantTurn(let turn) = items[1] else {
            Issue.record("Expected user + assistantTurn")
            return
        }
        #expect(userID == "msg:u-1#1")
        #expect(turn.id == "run:run-multi-1")
        #expect(turn.summaryLabel == "Worked for 32s")
        #expect(turn.finalMessage?.id == "a-final")
        // Whitespace-only thinking on finalMessage is stripped from both finalMessage and workSteps.
        #expect(turn.finalMessage?.content == [.text("It is sunny and 21C in Fixtureville.")])
        // Steps: thinking, narration, weather call, geocode nested call, weather result, result text narration.
        #expect(turn.workSteps.count == 6)
    }

    @Test func finalMessageThinkingMovesIntoDisclosureAndLiveTurnHidesSummary() {
        let user = ChatMessage(
            role: "user", id: "u1", content: [.text("Explain")],
            timestamp: 1_700_000_000_000, idempotencyKey: "r1:user"
        )
        let finalWithThinking = ChatMessage(
            role: "assistant", id: "a1",
            content: [.thinking("Deep thought"), .text("Here is the answer.")],
            timestamp: 1_700_000_010_000, runId: "r1",
            recordTimestampMs: 1_700_000_072_000, stopReason: "stop"
        )
        let completed = ChatTimelineBuilder.build(messages: [user, finalWithThinking])
        guard case .assistantTurn(let turn) = completed.last else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(turn.summaryLabel == "Worked for 1m 12s")
        #expect(turn.workSteps.count == 1)
        #expect(turn.finalMessage?.content == [.text("Here is the answer.")])

        // While active, no completed summary label is shown.
        let toolStep = ChatMessage(
            role: "assistant", id: "a-step",
            content: [.tool(kind: .call, callID: "c1", name: "search", detail: nil)],
            timestamp: 1_700_000_002_000, runId: "r-live", stopReason: "toolUse"
        )
        var liveReply = StreamingReply(id: "r-live")
        liveReply.text = "Streaming..."
        let liveItems = ChatTimelineBuilder.build(messages: [toolStep], activeRun: liveReply)
        #expect(liveItems.count == 1)
        guard case .assistantTurn(let liveTurn) = liveItems.first else {
            Issue.record("Expected merged live turn")
            return
        }
        #expect(liveTurn.id == "run:r-live")
        #expect(liveTurn.summaryLabel == nil)
        #expect(liveTurn.liveState?.isActive == true)
        #expect(liveTurn.liveState?.text == "Streaming...")
        #expect(liveTurn.workSteps.count == 1)
    }

    @Test func missingUserAtPaginationBoundaryUsesStepCountFallbackUntilPrepended() {
        let step1 = ChatMessage(
            role: "assistant", id: "a1",
            content: [.tool(kind: .call, callID: "c1", name: "read", detail: nil)],
            timestamp: 1_700_000_002_000, runId: "r-page", stopReason: "toolUse"
        )
        let finalMsg = ChatMessage(
            role: "assistant", id: "a2",
            content: [.text("Done")],
            timestamp: 1_700_000_010_000, runId: "r-page",
            recordTimestampMs: 1_700_000_032_000, stopReason: "stop"
        )
        // Without user row, MUST NOT substitute step1.timestamp (never "Worked for 30s").
        let partial = ChatTimelineBuilder.build(messages: [step1, finalMsg])
        guard case .assistantTurn(let partialTurn) = partial.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(partialTurn.summaryLabel == "Used 1 tool")

        // Once Load Earlier Messages prepends user row, recomputes exact duration.
        let user = ChatMessage(
            role: "user", id: "u1", content: [.text("Go")],
            timestamp: 1_700_000_000_000, idempotencyKey: "r-page:user"
        )
        let full = ChatTimelineBuilder.build(messages: [user, step1, finalMsg])
        guard case .assistantTurn(let fullTurn) = full.last else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(fullTurn.summaryLabel == "Worked for 32s")
        #expect(fullTurn.id == partialTurn.id)
    }

    @Test func loneToolUseNotPromotedAndLegacyFinalsStaySeparateAndActiveSuppressedOnPersistedStop() {
        let loneTool = ChatMessage(
            role: "assistant", id: "t1", content: [.text("Calling tool...")],
            runId: "r-tool", stopReason: "toolUse"
        )
        let toolItems = ChatTimelineBuilder.build(messages: [loneTool])
        guard case .assistantTurn(let toolTurn) = toolItems.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(toolTurn.finalMessage == nil)
        #expect(toolTurn.workSteps.count == 1)

        // Unrelated legacy finals without stopReason stay separate turns.
        let legacy1 = ChatMessage(role: "assistant", id: "l1", content: [.text("First reply")])
        let legacy2 = ChatMessage(role: "assistant", id: "l2", content: [.text("Second reply")])
        let legacyItems = ChatTimelineBuilder.build(messages: [legacy1, legacy2])
        #expect(legacyItems.count == 2)
        #expect(legacyItems[0].id == "msg:l1#1")
        #expect(legacyItems[1].id == "msg:l2#1")

        // Active prose suppressed once persisted stop exists for same runId.
        let persistedStop = ChatMessage(
            role: "assistant", id: "s1", content: [.text("Committed")],
            runId: "r-race", stopReason: "stop"
        )
        var active = StreamingReply(id: "r-race")
        active.text = "Duplicate live prose"
        let raced = ChatTimelineBuilder.build(messages: [persistedStop], activeRun: active)
        #expect(raced.count == 1)
        guard case .assistantTurn(let racedTurn) = raced.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(racedTurn.liveState == nil)
        #expect(racedTurn.finalMessage?.id == "s1")
    }

    @Test func pendingReplyAnchorsBeforeLaterUserAndNamespacedIDsSurviveCollisions() {
        let user1 = ChatMessage(role: "user", id: "u1", content: [.text("First")], idempotencyKey: "rA:user")
        let user2 = ChatMessage(role: "user", id: "u2", content: [.text("Second")], idempotencyKey: "rB:user")
        var replyA = StreamingReply(id: "rA")
        replyA.text = "Delayed A"
        replyA.endState = .final
        let pendingA = PendingReply(reply: replyA, anchorMessageID: "u1")

        let items = ChatTimelineBuilder.build(messages: [user1, user2], finishedReplies: [pendingA])
        #expect(items.count == 3)
        #expect(items[0].id == "msg:u1#1")
        #expect(items[1].id == "run:rA")
        #expect(items[2].id == "msg:u2#1")

        // Colliding message IDs produce distinct namespaced IDs, and prepending an older duplicate keeps newer stable.
        let dup1 = ChatMessage(role: "user", id: "same", content: [.text("One")])
        let dup2 = ChatMessage(role: "user", id: "same", content: [.text("Two")])
        let beforePrepend = ChatTimelineBuilder.build(messages: [dup2])
        let afterPrepend = ChatTimelineBuilder.build(messages: [dup1, dup2])
        #expect(afterPrepend.count == 2)
        #expect(afterPrepend[1].id == beforePrepend[0].id)
        #expect(afterPrepend[0].id != afterPrepend[1].id)
    }

    @Test func pendingOverlayPrecedenceLegacyStopSuppressionAndPendingFIFOOrdering() {
        // Same-run narration + toolCall without stopReason must NOT swallow pending final overlay.
        let intermediate = ChatMessage(
            role: "assistant", id: "i1",
            content: [.text("Looking it up..."), .tool(kind: .call, callID: "c1", name: "web", detail: nil)],
            runId: "r-mid"
        )
        var pendingFinal = StreamingReply(id: "r-mid")
        pendingFinal.finalMessage = ChatMessage(role: "assistant", id: "f1", content: [.text("Final answer")])
        pendingFinal.endState = .final
        let merged = ChatTimelineBuilder.build(
            messages: [intermediate], finishedReplies: [PendingReply(reply: pendingFinal)]
        )
        #expect(merged.count == 1)
        guard case .assistantTurn(let turn) = merged.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(turn.finalMessage?.content == [.text("Final answer")])
        #expect(turn.workSteps.count == 2)

        // Legacy idempotencyKey stop suppresses active live prose.
        let legacyStop = ChatMessage(
            role: "assistant", id: "ls1", content: [.text("Committed legacy")],
            idempotencyKey: "r-leg", stopReason: "stop"
        )
        var liveLegacy = StreamingReply(id: "r-leg")
        liveLegacy.text = "Duplicate live"
        let legItems = ChatTimelineBuilder.build(messages: [legacyStop], activeRun: liveLegacy)
        guard case .assistantTurn(let legTurn) = legItems.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(legTurn.liveState == nil)
    }

    @Test func pendingRepliesPreserveFIFOAndPositionUntetheredBeforeLaterUser() {
        // Two pendings with same anchor preserve FIFO order, and untethered pending A precedes later user B.
        let user0 = ChatMessage(role: "user", id: "u0", content: [.text("Zero")])
        let userB = ChatMessage(role: "user", id: "uB", content: [.text("B")], idempotencyKey: "rB:user")
        var reply1 = StreamingReply(id: "r1")
        reply1.text = "One"
        reply1.endState = .final
        var reply2 = StreamingReply(id: "r2")
        reply2.text = "Two"
        reply2.endState = .final
        let fifo = ChatTimelineBuilder.build(
            messages: [user0],
            finishedReplies: [
                PendingReply(reply: reply1, anchorMessageID: "u0"),
                PendingReply(reply: reply2, anchorMessageID: "u0")
            ]
        )
        #expect(fifo.map(\.id) == ["msg:u0#1", "run:r1", "run:r2"])

        var replyA = StreamingReply(id: "rA")
        replyA.text = "A"
        replyA.endState = .final
        var replyB = StreamingReply(id: "rB")
        replyB.text = "B"
        replyB.endState = .final
        let ordered = ChatTimelineBuilder.build(
            messages: [userB],
            finishedReplies: [
                PendingReply(reply: replyA, anchorMessageID: "trimmed-uA"),
                PendingReply(reply: replyB, anchorMessageID: "uB")
            ]
        )
        #expect(ordered.map(\.id) == ["run:rA", "msg:uB#1", "run:rB"])
    }

    @Test func extremeTimestampsIntermediateImagesAndDisjointRepeatedRunsStaySafe() {
        // Extreme 1e30 timestamp never traps and falls back to step count; future user is ignored.
        let step = ChatMessage(
            role: "toolResult", id: "tr-img",
            content: [.remoteImage("media://inbound/chart.png")],
            timestamp: 1e30, runId: "r-img"
        )
        let finalMsg = ChatMessage(
            role: "assistant", id: "a-img", content: [.text("See chart")],
            timestamp: 1e30, runId: "r-img", recordTimestampMs: 1e30, stopReason: "stop"
        )
        let futureUser = ChatMessage(
            role: "user", id: "u-future", content: [.text("Later")],
            timestamp: 1_700_000_000_000, idempotencyKey: "r-img:user"
        )
        let items = ChatTimelineBuilder.build(messages: [step, finalMsg, futureUser])
        guard case .assistantTurn(let imgTurn) = items.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(
            imgTurn.workSteps.contains {
                if case .images(_, "tr-img", [.remoteImage("media://inbound/chart.png")]) = $0 { return true }
                return false
            })
        #expect(imgTurn.summaryLabel == "1 step")

        // Non-contiguous repeated runs x, x, x#2 all get disjoint IDs.
        let run1 = ChatMessage(role: "assistant", id: "a1", content: [.text("1")], runId: "x", stopReason: "stop")
        let sep = ChatMessage(role: "user", id: "u1", content: [.text("sep")])
        let run2 = ChatMessage(role: "assistant", id: "a2", content: [.text("2")], runId: "x", stopReason: "stop")
        let run3 = ChatMessage(role: "assistant", id: "a3", content: [.text("3")], runId: "x#2", stopReason: "stop")
        let disjoint = ChatTimelineBuilder.build(messages: [run1, sep, run2, run3])
        #expect(Set(disjoint.map(\.id)).count == disjoint.count)
    }

    @Test func finalImagesAreNotDuplicatedInWorkStepsAndPendingAStaysBeforeReconciledB() {
        let finalWithImages = ChatMessage(
            role: "assistant", id: "a-pics",
            content: [.text("Here"), .image(Data([1, 2])), .remoteImage("media://inbound/p.jpg")],
            runId: "r-pics", stopReason: "stop"
        )
        let picItems = ChatTimelineBuilder.build(messages: [finalWithImages])
        guard case .assistantTurn(let picTurn) = picItems.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(picTurn.workSteps.isEmpty)
        #expect(picTurn.summaryLabel == nil)
        #expect(picTurn.finalMessage?.content.count == 3)

        // Untethered pending A with successorRunIDs ["rB"] stays before B even after B is reconciled.
        let userB = ChatMessage(role: "user", id: "uB", content: [.text("B")], idempotencyKey: "rB:user")
        let finalB = ChatMessage(
            role: "assistant", id: "aB", content: [.text("Done B")], runId: "rB", stopReason: "stop")
        var replyA = StreamingReply(id: "rA")
        replyA.text = "Delayed A"
        replyA.endState = .final
        let pendingA = PendingReply(reply: replyA, anchorMessageID: "trimmed-uA", successorRunIDs: ["rB"])
        let ordered = ChatTimelineBuilder.build(messages: [userB, finalB], finishedReplies: [pendingA])
        #expect(ordered.map(\.id) == ["run:rA", "msg:uB#1", "run:rB"])
    }

    @Test func completedPendingReplyRetainsStreamedActivityWithoutDuplicates() {
        var reply = StreamingReply(id: "r-act")
        reply.activityBlocks = [
            .tool(kind: .call, callID: "c1", name: "search", detail: "q"),
            .tool(kind: .result, callID: "c1", name: "search", detail: "ok")
        ]
        reply.finalMessage = ChatMessage(role: "assistant", id: "f1", content: [.text("Done")], runId: "r-act")
        reply.endState = .final
        let items = ChatTimelineBuilder.build(
            messages: [], finishedReplies: [PendingReply(reply: reply, anchorMessageID: nil)]
        )
        guard case .assistantTurn(let turn) = items.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(turn.workSteps.count == 2)
        #expect(turn.summaryLabel == "Used 1 tool")

        // Thinking-only aborted history row preserves streamed partial prose on liveState.
        let thinkingAborted = ChatMessage(
            role: "assistant", id: "a-think", content: [.thinking("plan")], runId: "r-abort", stopReason: "aborted"
        )
        var abortedReply = StreamingReply(id: "r-abort")
        abortedReply.text = "Streamed partial"
        abortedReply.endState = .aborted
        let abortedItems = ChatTimelineBuilder.build(
            messages: [thinkingAborted], finishedReplies: [PendingReply(reply: abortedReply, anchorMessageID: nil)]
        )
        guard case .assistantTurn(let abortedTurn) = abortedItems.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(abortedTurn.liveState?.text == "Streamed partial")
        #expect(abortedTurn.liveState?.endState == .aborted)
    }

    @Test func legacyAbortedAndErrorRowsCloseTurnAndOverlayFinalWinsOverNonCommittingRow() {
        let thinking = ChatMessage(role: "assistant", id: "l-th", content: [.thinking("plan")])
        let answer = ChatMessage(role: "assistant", id: "l-ans", content: [.text("Answer")], stopReason: "stop")
        let grouped = ChatTimelineBuilder.build(messages: [thinking, answer])
        #expect(grouped.count == 1)

        let aborted = ChatMessage(role: "assistant", id: "l-ab", content: [.text("Stopped")], stopReason: "aborted")
        let errored = ChatMessage(role: "assistant", id: "l-er", content: [.text("Failed")], stopReason: "error")
        let next = ChatMessage(role: "assistant", id: "l-ok", content: [.text("Recovered")], stopReason: "stop")
        let legacyItems = ChatTimelineBuilder.build(messages: [aborted, errored, next])
        #expect(legacyItems.count == 3)

        // Retained overlayFinal wins over non-committing history row (e.g. aborted row before final).
        let staleAborted = ChatMessage(
            role: "assistant", id: "a-stale", content: [.thinking("retry")], runId: "r-win", stopReason: "aborted"
        )
        var pendingFinal = StreamingReply(id: "r-win")
        pendingFinal.finalMessage = ChatMessage(
            role: "assistant", id: "a-final", content: [.text("Final overlay")], runId: "r-win"
        )
        pendingFinal.endState = .final
        let overlayItems = ChatTimelineBuilder.build(
            messages: [staleAborted], finishedReplies: [PendingReply(reply: pendingFinal)]
        )
        guard case .assistantTurn(let winTurn) = overlayItems.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(winTurn.finalMessage?.content == [.text("Final overlay")])
        #expect(winTurn.workSteps.count == 1)
    }

    @Test func overlayProseMergesIntoImageOnlyHistoryFinalPreservingHistoryIDAndOverlayWork() {
        let histImg = ChatBlock.remoteImage("media://inbound/a.jpg")
        let extraImg = ChatBlock.remoteImage("media://inbound/b.jpg")
        let imgOnlyRow = ChatMessage(
            role: "assistant", id: "h-img", content: [histImg], runId: "r-img", stopReason: "stop"
        )
        var imgOverlay = StreamingReply(id: "r-img")
        imgOverlay.finalMessage = ChatMessage(
            role: "assistant", id: "o-final",
            content: [.thinking("check"), .text("A"), .text("B"), .text("A"), histImg, extraImg], runId: "r-img"
        )
        imgOverlay.endState = .final
        let mergedItems = ChatTimelineBuilder.build(
            messages: [imgOnlyRow], finishedReplies: [PendingReply(reply: imgOverlay)]
        )
        guard case .assistantTurn(let turn) = mergedItems.first else {
            Issue.record("Expected assistantTurn")
            return
        }
        #expect(turn.finalMessage?.id == "h-img")
        #expect(turn.finalMessage?.content == [histImg, .text("A"), .text("B"), .text("A"), extraImg])
        #expect(turn.workSteps.count == 1)
        if case .thinking(_, let text) = turn.workSteps.first {
            #expect(text == "check")
        } else {
            Issue.record("No step")
        }
    }
}

private final class TurnFixtureAnchor: NSObject {}
