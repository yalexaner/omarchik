import Foundation
import Testing
import UIKit

@testable import Omarchik

struct TranscriptPerformanceTests {
    @Test func tailFollowsLayoutButYieldsToSmallUpwardDragDuringStreaming() {
        let start = ChatTailFollow.Viewport(offset: 500, height: 500, contentHeight: 1_000, bottomInset: 0)
        let keyboard = ChatTailFollow.Viewport(offset: 500, height: 250, contentHeight: 1_000, bottomInset: 0)
        let caughtUp = ChatTailFollow.Viewport(offset: 750, height: 250, contentHeight: 1_000, bottomInset: 0)
        let dragging = ChatTailFollow.Viewport(offset: 741, height: 250, contentHeight: 1_030, bottomInset: 0)
        let prepended = ChatTailFollow.Viewport(offset: 841, height: 250, contentHeight: 1_130, bottomInset: 0)
        var follow = ChatTailFollow()
        let followsKeyboard = follow.update(from: start, to: keyboard)
        #expect(followsKeyboard)
        #expect(!follow.showReturnButton)
        _ = follow.update(from: keyboard, to: caughtUp)

        follow.isUserScrolling = true
        let followsDrag = follow.update(from: caughtUp, to: dragging)
        #expect(!followsDrag)
        follow.isUserScrolling = false
        #expect(!follow.canScroll && follow.showReturnButton)
        let followsPrepend = follow.update(from: dragging, to: prepended)
        #expect(!followsPrepend)
        #expect(follow.showReturnButton)

        follow.returnToTail()
        #expect(follow.canScroll && !follow.showReturnButton)
    }

    @Test func interactiveKeyboardDismissalDistinguishesLayoutFromUpwardDrag() {
        let keyboard = ChatTailFollow.Viewport(offset: 750, height: 250, contentHeight: 1_000, bottomInset: 0)
        let resized = ChatTailFollow.Viewport(offset: 700, height: 300, contentHeight: 1_000, bottomInset: 0)
        let dragged = ChatTailFollow.Viewport(offset: 690, height: 300, contentHeight: 1_000, bottomInset: 0)
        var resizeOnly = ChatTailFollow()
        resizeOnly.isUserScrolling = true
        _ = resizeOnly.update(from: keyboard, to: resized)
        resizeOnly.isUserScrolling = false
        #expect(!resizeOnly.showReturnButton)
        let streamed = ChatTailFollow.Viewport(offset: 700, height: 300, contentHeight: 1_030, bottomInset: 0)
        let followsStream = resizeOnly.update(from: resized, to: streamed)
        #expect(followsStream)

        var interactiveDrag = ChatTailFollow()
        interactiveDrag.isUserScrolling = true
        _ = interactiveDrag.update(from: keyboard, to: dragged)
        interactiveDrag.isUserScrolling = false
        #expect(interactiveDrag.showReturnButton)
        #expect(!interactiveDrag.canScroll)
    }

    @Test func gestureEndReattachesAfterReturningToGrowingTailButPassiveResizeDoesNot() {
        let start = ChatTailFollow.Viewport(offset: 500, height: 500, contentHeight: 1_000, bottomInset: 0)
        let dragged = ChatTailFollow.Viewport(offset: 480, height: 500, contentHeight: 1_000, bottomInset: 0)
        let reached = ChatTailFollow.Viewport(offset: 520, height: 500, contentHeight: 1_020, bottomInset: 0)
        let streamed = ChatTailFollow.Viewport(offset: 520, height: 500, contentHeight: 1_050, bottomInset: 0)
        var follow = ChatTailFollow()
        follow.beginInteraction(at: start)
        _ = follow.update(from: start, to: dragged)
        #expect(follow.showReturnButton)
        follow.endInteraction(at: reached)
        let followsStream = follow.update(from: reached, to: streamed)
        #expect(followsStream && !follow.showReturnButton)

        var passive = ChatTailFollow()
        passive.beginInteraction(at: start)
        _ = passive.update(from: start, to: dragged)
        let resized = ChatTailFollow.Viewport(offset: 480, height: 520, contentHeight: 1_000, bottomInset: 0)
        passive.endInteraction(at: resized)
        let grew = ChatTailFollow.Viewport(offset: 480, height: 520, contentHeight: 1_050, bottomInset: 0)
        let followedResize = passive.update(from: resized, to: grew)
        #expect(!followedResize && passive.showReturnButton)
    }

    @Test func shrinkAccountsForOnlyTheResidualUpwardDrag() {
        let start = ChatTailFollow.Viewport(offset: 1_100, height: 500, contentHeight: 1_600, bottomInset: 0)
        let combined = ChatTailFollow.Viewport(offset: 850, height: 500, contentHeight: 1_500, bottomInset: 0)
        let layout = ChatTailFollow.Viewport(offset: 1_000, height: 500, contentHeight: 1_500, bottomInset: 0)
        let grown = ChatTailFollow.Viewport(offset: 1_000, height: 500, contentHeight: 1_550, bottomInset: 0)

        var drag = ChatTailFollow()
        drag.beginInteraction(at: start)
        drag.endInteraction(at: combined)
        #expect(drag.showReturnButton && !drag.canScroll)

        var passive = ChatTailFollow()
        passive.beginInteraction(at: start)
        passive.endInteraction(at: layout)
        let shouldFollow = passive.update(from: layout, to: grown)
        #expect(shouldFollow && !passive.showReturnButton)
    }

    @Test func downwardTravelDoesNotMaskAnUpwardReversalWhileStreaming() {
        let start = ChatTailFollow.Viewport(offset: 500, height: 500, contentHeight: 1_000, bottomInset: 0)
        let down = ChatTailFollow.Viewport(offset: 550, height: 500, contentHeight: 1_100, bottomInset: 0)
        let reversal = ChatTailFollow.Viewport(offset: 540, height: 500, contentHeight: 1_120, bottomInset: 0)
        var follow = ChatTailFollow()
        follow.beginInteraction(at: start)
        _ = follow.update(from: start, to: down)
        _ = follow.update(from: down, to: reversal)
        follow.endInteraction(at: reversal)
        #expect(follow.showReturnButton)
        #expect(!follow.canScroll)
    }

    @Test func slowDragAccumulatesButOscillatingJitterDoesNotDetach() {
        func viewport(_ offset: CGFloat) -> ChatTailFollow.Viewport {
            .init(offset: offset, height: 500, contentHeight: 1_000, bottomInset: 0)
        }
        var slow = ChatTailFollow()
        var previous = viewport(500)
        slow.beginInteraction(at: previous)
        for sample in 1...8 {
            let current = viewport(500 - CGFloat(sample) / 4)
            _ = slow.update(from: previous, to: current)
            previous = current
        }
        slow.endInteraction(at: previous)
        #expect(slow.showReturnButton && !slow.canScroll)

        var jitter = ChatTailFollow()
        jitter.beginInteraction(at: viewport(500))
        for _ in 0..<8 {
            _ = jitter.update(from: viewport(500), to: viewport(499.75))
            _ = jitter.update(from: viewport(499.75), to: viewport(500))
        }
        jitter.endInteraction(at: viewport(500))
        let grew = ChatTailFollow.Viewport(offset: 500, height: 500, contentHeight: 1_030, bottomInset: 0)
        let followsGrowth = jitter.update(from: viewport(500), to: grew)
        #expect(followsGrowth && !jitter.showReturnButton)
    }

    @Test(arguments: [false, true])
    func gapFromThirtyThreeAliasPairsKeepsPartialAfterOlderHistoryAndBeforeEvictedSuccessors(reset: Bool) throws {
        let older = historyRow("older-history")
        var chat = pendingChat(after: [older, ChatMessage(role: "user", id: "anchor", content: [.text("First")])])
        recordSuccessors(33, in: &chat)
        let pending = try #require(chat.finishedReplies.first)
        #expect(!pending.successorRunIDs.contains("confirmed-16"))
        #expect(pending.lostSuccessorIDs)
        try replaceTail([older, historyRow("confirmed-16"), historyRow("confirmed-17")], in: &chat, reset: reset)
        #expect(orderedRuns(chat) == ["older-history", "partial", "confirmed-16", "confirmed-17"])
    }

    @Test func sixtyFiveAliasPairsPlacePartialBeforeAnEvictedRunAndAKnownSuccessor() throws {
        let anchor = ChatMessage(role: "user", id: "anchor", content: [.text("First")], timestamp: 200)
        var chat = pendingChat(after: [anchor])
        recordSuccessors(65, in: &chat)
        let pending = try #require(chat.finishedReplies.first)
        #expect(!pending.successorRunIDs.contains("confirmed-16"))
        #expect(pending.successorRunIDs.contains("confirmed-64"))
        try replaceTail(
            [historyRow("prior", time: 100), historyRow("confirmed-16", time: 200), historyRow("confirmed-64")],
            in: &chat
        )
        #expect(orderedRuns(chat) == ["prior", "partial", "confirmed-16", "confirmed-64"])
        try replaceTail([historyRow("confirmed-16"), historyRow("confirmed-17")], in: &chat)
        #expect(orderedRuns(chat) == ["partial", "confirmed-16", "confirmed-17"])
    }

    @Test func thousandAliasPairsKeepPartialAheadOfUntimestampedTailWithNoRetainedIDs() throws {
        let anonymous = ChatMessage(role: "assistant", id: "", content: [.text("Earlier anonymous row")])
        let anchor = ChatMessage(role: "user", id: "anchor", content: [.text("First")])
        var chat = pendingChat(after: [anonymous, anchor])
        recordSuccessors(1_000, in: &chat)
        let pending = try #require(chat.finishedReplies.first)
        #expect(pending.successorRunIDs.count == PendingReply.maxSuccessorRunIDs)
        #expect(pending.lostSuccessorIDs)
        let runs = ["confirmed-16", "confirmed-17", "confirmed-500"]
        #expect(pending.successorRunIDs.allSatisfy { !runs.contains($0) })
        let first = ChatMessage(
            role: "assistant", id: "", content: [.text("Later anonymous row")], runId: runs[0], stopReason: "stop"
        )
        try replaceTail([first] + runs.dropFirst().map { historyRow($0) }, in: &chat)
        #expect(orderedRuns(chat) == ["partial"] + runs)
    }

    private func pendingChat(after messages: [ChatMessage]) -> Chat {
        var chat = Chat(messages: messages)
        var partial = StreamingReply(id: "partial")
        partial.text = "Partial answer"
        partial.endState = .aborted
        chat.recordFinishedReply(partial)
        return chat
    }

    private func recordSuccessors(_ count: Int, in chat: inout Chat) {
        for index in 0..<count {
            chat.recordSuccessorRun("logical-\(index)")
            chat.recordSuccessorAlias("confirmed-\(index)", for: "logical-\(index)")
        }
    }

    private func replaceTail(_ rows: [ChatMessage], in chat: inout Chat, reset: Bool = true) throws {
        let envelope = Data(#"{"windowReset":\#(reset)}"#.utf8)
        let history = try JSONDecoder().decode(ChatHistory.self, from: envelope)
        chat.replaceTail(with: rows, from: history)
    }

    private func historyRow(_ run: String, time: Double? = nil) -> ChatMessage {
        ChatMessage(
            role: "assistant", id: "row-\(run)", content: [.text(run)], runId: run,
            recordTimestampMs: time, stopReason: "stop"
        )
    }

    private func orderedRuns(_ chat: Chat) -> [String] {
        ChatTimelineBuilder.build(messages: chat.messages, finishedReplies: chat.finishedReplies).compactMap {
            if case .assistantTurn(let turn) = $0 { return turn.runId }
            return nil
        }
    }

    @Test func evictedSuccessorsStillAnchorPartialBeforeEarliestRecognizedRun() throws {
        var chat = Chat()
        var partial = StreamingReply(id: "partial")
        partial.text = "Partial answer"
        partial.endState = .aborted
        chat.messages = [ChatMessage(role: "user", id: "original-anchor", content: [.text("First")])]
        chat.recordFinishedReply(partial)
        for index in 0..<90 {
            chat.recordSuccessorRun("logical-\(index)")
            chat.recordSuccessorAlias("confirmed-\(index)", for: "logical-\(index)")
        }
        let pending = try #require(chat.finishedReplies.first)
        #expect(pending.successorRunIDs.count == PendingReply.maxSuccessorRunIDs)
        #expect(pending.lostSuccessorIDs)
        #expect(pending.successorRunIDs.contains("confirmed-0"))
        #expect(pending.successorRunIDs.contains("confirmed-89"))
        let history = [
            ChatMessage(
                role: "assistant", content: [.text("First successor")], runId: "confirmed-0", stopReason: "stop"),
            ChatMessage(role: "assistant", content: [.text("Latest")], runId: "confirmed-89", stopReason: "stop")
        ]
        let timeline = ChatTimelineBuilder.build(messages: history, finishedReplies: chat.finishedReplies)
        let first = try #require(timeline.first)
        if case .assistantTurn(let turn) = first {
            #expect(turn.liveState?.text == "Partial answer")
        } else {
            Issue.record("Expected the unmatched partial before retained successor rows")
        }
    }

    @Test func replacementDeltaClearsPreviousStepActivity() throws {
        let delta = try JSONDecoder().decode(
            ChatEvent.self,
            from: Data(
                #"{"sessionKey":"s","runId":"r","seq":2,"state":"delta","replace":true,"deltaText":"Next"}"#.utf8)
        )
        var run = StreamingReply(id: "r")
        run.text = "Previous"
        run.activityBlocks = [.thinking("Previous step")]
        run.apply(delta)
        #expect(run.text == "Next")
        #expect(run.activityBlocks.isEmpty)
    }

    @MainActor
    @Test func decodedThumbnailsAreReusedAtTheSameSize() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40))
        let data = renderer.pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        let cache = ChatThumbnailCache()
        let first = try #require(await cache.image(data, pixels: 24))
        let second = try #require(await cache.image(Data(data), pixels: 24))
        let smaller = try #require(await cache.image(data, pixels: 8))
        #expect(first === second)
        #expect(first !== smaller)
        #expect(first.width == 24 && smaller.width == 8)
    }
}
