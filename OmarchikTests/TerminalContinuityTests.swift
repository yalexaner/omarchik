import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TerminalContinuityTests {
    @MainActor
    private final class MountedContinuity {
        let clock = ControlledFlushClock()
        let host: TranscriptTestHost
        let listView: UICollectionView
        var chat: Chat
        var run: StreamingReply
        let turnID: String
        let path: IndexPath
        let markdown: ChatMarkdownPresentation
        let liveHeight, expectedOffset: CGFloat
        private var token: NSKeyValueObservation?
        private(set) var maxDrift: CGFloat = 0
        private(set) var summary = ""

        init(preambles: [String], liveBody: String) async throws {
            host = TranscriptTestHost.make(state: ChatTranscriptUIState(holdSleep: clock.sleep))
            listView = try #require(host.controller.collectionView)
            run = makeSteppedReply("r-cont", preambles: preambles, finalStep: liveBody)
            chat = TranscriptTestHost.makeTwoTurnChat(lines: 10)
            chat.messages.append(
                ChatMessage(
                    role: "user", id: "u2", content: [.text("T2")], timestamp: 10_000, idempotencyKey: "r-cont:user"))
            chat.run = run
            host.apply(chat: chat, resting: 60)
            try await host.awaitFullySettled()
            turnID = try #require(host.controller.lastItemIDs.last)
            path = try #require(host.controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: turnID)))
            markdown = host.state.markdownPresentation(
                for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
            try await TranscriptTestHost.waitUntil { [listView, markdown, path, host] in
                listView.layoutIfNeeded()
                return markdown.displayedSource?.text == liveBody && !markdown.elements.isEmpty
                    && (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > 800
                    && host.controller.passiveFlush.pendingRows.isEmpty && host.controller.passiveFlush.flushTask == nil
            }
            liveHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
            let inset = listView.adjustedContentInset
            let maxY = listView.contentSize.height - listView.bounds.height + inset.bottom
            listView.setContentOffset(CGPoint(x: 0, y: max(200, maxY - 24)), animated: false)
            listView.layoutIfNeeded()
            expectedOffset = listView.contentOffset.y
            let frame = listView.layoutAttributesForItem(at: path)?.frame ?? .zero
            let top = expectedOffset + inset.top
            #expect(expectedOffset >= 200 && frame.minY < top && frame.maxY > top)
            token = listView.observe(\.contentOffset, options: [.new]) { [weak self] _, change in
                let offsetY = change.newValue?.y
                MainActor.assumeIsolated { self?.sample(offsetY: offsetY) }
            }
        }
        var rowHeight: CGFloat { listView.layoutAttributesForItem(at: path)?.frame.height ?? 0 }
        func currentTurn() throws -> AssistantTurn {
            guard case .assistantTurn(let turn) = host.state.box(for: turnID)?.item else {
                throw GatewayError.invalidResponse
            }
            return turn
        }
        func sample(offsetY: CGFloat? = nil) {
            let inset = listView.adjustedContentInset
            let maxY = max(-inset.top, listView.contentSize.height - listView.bounds.height + inset.bottom)
            let currentY = offsetY ?? listView.contentOffset.y
            let drift = abs(currentY - min(expectedOffset, maxY))
            if drift > maxDrift { (maxDrift, summary) = (drift, "drift=\(drift) y=\(currentY) max=\(maxY)") }
        }
        func waitSettled(text: String) async throws {
            try await TranscriptTestHost.waitUntil {
                listView.layoutIfNeeded()
                return markdown.displayedSource?.text == text && markdown.displayedIsSettled
                    && rowHeight >= liveHeight && host.controller.passiveFlush.pendingRows.isEmpty
                    && host.controller.passiveFlush.flushTask == nil
            }
            try await host.awaitFullySettled()
            listView.layoutIfNeeded()
            sample()
        }
        func tearDown() {
            token?.invalidate()
            clock.cancelAll()
            host.tearDown()
        }
    }

    @MainActor
    private struct HoldHarness {
        let clock = ControlledFlushClock()
        let uiState: ChatTranscriptUIState
        var scope: String
        var chat: Chat
        var run: StreamingReply

        init(scope: String, runID: String, preambles: [String] = [], step: String = "", user: String? = nil) {
            uiState = ChatTranscriptUIState(holdSleep: clock.sleep)
            let built = makeSteppedReply(runID, preambles: preambles, finalStep: step)
            let messages = user.map { [ChatMessage(role: "user", id: "u-\(runID)", content: [.text($0)])] } ?? []
            (self.scope, self.chat, self.run) = (scope, Chat(messages: messages, run: built), built)
        }
        func tearDown(_ turnID: String? = nil, _ pres: ChatMarkdownPresentation? = nil) {
            if let turnID, let pres {
                let key = ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0")
                uiState.releaseMarkdownPresentation(for: key, matching: pres)
            }
            clock.cancelAll()
        }
        mutating func sync(isConnected: Bool = true) -> [String] {
            chat.run = run
            return uiState.syncTimeline(scopeKey: scope, chat: chat, isConnected: isConnected)
        }
        mutating func mountProse(_ text: String) async throws -> (String, ChatMarkdownPresentation) {
            let turnID = try #require(sync().last)
            let key = ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0")
            let pres = uiState.retainMarkdownPresentation(for: key)
            try await submitProse(pres, turnID: turnID, text: text, stepRev: run.stepRevision)
            return (turnID, pres)
        }
        func submitProse(_ pres: ChatMarkdownPresentation, turnID: String, text: String, stepRev: Int) async throws {
            let ctx = ChatMarkdownStreamContext(
                turnID: turnID, replaceRevision: stepRev, stepRevision: stepRev, isLive: true)
            pres.submit(.init(text: text), context: ctx)
            try await TranscriptTestHost.waitUntil { !pres.elements.isEmpty }
        }
        mutating func clearAndAwaitHold(seq: Int) async throws {
            run.apply(delta(run.id, seq: seq, text: "", replace: true))
            _ = sync()
            try await TranscriptTestHost.waitUntil { clock.activeCount == 1 }
        }
        mutating func finish(seq: Int, message: ChatMessage) {
            run.apply(terminalEvt(run.id, seq: seq, msg: message))
            chat.run = nil
            chat.recordFinishedReply(run)
            _ = uiState.syncTimeline(scopeKey: scope, chat: chat, isConnected: true)
        }
        func turn(_ id: String) throws -> AssistantTurn {
            guard case .assistantTurn(let turn) = uiState.box(for: id)?.item else { throw GatewayError.invalidResponse }
            return turn
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func mountedStraddlingLiveEmptyReplacePendingAggregateAndHistoryContinuity() async throws {
        let preambles = (1...4).map { "Tool preamble \($0) checking workspace state." }
        let line = "with multi-line analysis paragraphs that wrap naturally across the reading column."
        let liveBody = (0..<24).map { "Final **paragraph \($0)** \(line)" }.joined(separator: "\n\n")
        let (pendingBody, committedBody) = (liveBody + "\n\nPending closing.", liveBody + "\n\nCommitted closing.")
        let mounted = try await MountedContinuity(preambles: preambles, liveBody: liveBody)
        defer { mounted.tearDown() }
        let resetToken = mounted.markdown.resetToken

        mounted.run.apply(delta("r-cont", seq: 40, text: "", replace: true))
        mounted.chat.run = mounted.run
        mounted.host.apply(chat: mounted.chat, resting: 60)
        try await TranscriptTestHost.waitUntil { mounted.clock.activeCount == 1 }
        mounted.listView.layoutIfNeeded()
        mounted.sample()
        #expect(mounted.clock.scheduledDelays == [.milliseconds(150)] && mounted.markdown.resetToken == resetToken)
        #expect(!mounted.markdown.elements.isEmpty && mounted.rowHeight >= mounted.liveHeight - 2)
        #expect(try mounted.currentTurn().liveState?.text == liveBody)

        let aggText = (preambles + [pendingBody]).joined(separator: "\n\n")
        mounted.run.apply(terminalEvt("r-cont", seq: 41, msg: assistantMsg("a-cont", "r-cont", aggText, stamp: 93_000)))
        mounted.chat.run = nil
        mounted.chat.recordFinishedReply(mounted.run)
        mounted.host.apply(chat: mounted.chat, resting: 60)
        try await mounted.waitSettled(text: pendingBody)
        let pending = try mounted.currentTurn()
        #expect(mounted.clock.cancelledCount == 1 && mounted.clock.activeCount == 0)
        #expect(mounted.markdown.resetToken == resetToken && mounted.maxDrift <= 2, "\(mounted.summary)")
        #expect(pending.finalMessage?.content == [.text(pendingBody)] && pending.workSteps.count == 4)
        #expect(pending.summaryLabel == "Worked for 1m 23s")
        let work = ChatMessage(
            role: "assistant", id: "w-cont",
            content: [.text(preambles[0]), .tool(kind: .call, callID: "c1", name: "grep", detail: "q")],
            runId: "r-cont", stopReason: "toolUse")
        mounted.chat.messages += [work, assistantMsg("a-cont", "r-cont", committedBody, stamp: 93_000)]
        mounted.chat.reconcileFinishedReplies()
        mounted.host.apply(chat: mounted.chat, resting: 60)
        try await mounted.waitSettled(text: committedBody)
        #expect(mounted.markdown.resetToken == resetToken && mounted.maxDrift <= 2, "\(mounted.summary)")
    }
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func coldMountAndCoalescedClearToFinalNeverHoldOrResetProse() async throws {
        var cold = HoldHarness(scope: "s-cold", runID: "r-cold")
        defer { cold.tearDown() }
        _ = cold.sync()
        #expect(cold.clock.scheduledDelays.isEmpty)
        var harness = HoldHarness(
            scope: "s-coal", runID: "r-coal", preambles: ["Step A"], step: "Answer **coal**", user: "Q")
        let (turnID, pres) = try await harness.mountProse("Answer **coal**")
        defer { harness.tearDown(turnID, pres) }
        let resetToken = pres.resetToken
        harness.run.apply(delta("r-coal", seq: 10, text: "", replace: true))
        harness.finish(seq: 11, message: assistantMsg("m-coal", "r-coal", "Step A\n\nAnswer **coal**."))
        let turn = try harness.turn(turnID)
        #expect(harness.clock.scheduledDelays.isEmpty && pres.resetToken == resetToken && !pres.elements.isEmpty)
        #expect(turn.finalMessage?.content == [.text("Answer **coal**.")] && turn.workSteps.count == 1)
    }
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func repeatedEmptySyncPropagatesMetadataAndConnectionThenExpiresToWorking() async throws {
        var harness = HoldHarness(
            scope: "s-exp", runID: "r-exp", preambles: ["Checking repo"], step: "Ready answer", user: "Go")
        harness.chat.messages.append(
            ChatMessage(
                role: "assistant", id: "t-exp", content: [.thinking("check")], runId: "r-exp", stopReason: "toolUse"))
        let (turnID, pres) = try await harness.mountProse("Ready answer")
        defer { harness.tearDown(turnID, pres) }
        harness.run.phase = "waiting_tool"
        try await harness.clearAndAwaitHold(seq: 10)
        #expect(harness.clock.scheduledDelays == [.milliseconds(150)])
        let notice = ChatMessage(
            role: "assistant", id: "n-exp", content: [.text("Switched model.")], runId: "r-exp", stopReason: "stop",
            provider: "openclaw", model: "delivery-mirror", deliveryMirror: DeliveryMirror(kind: "model-fallback"))
        harness.chat.messages.append(notice)
        _ = harness.sync(isConnected: false)
        #expect(harness.uiState.box(for: turnID)?.isConnected == false && harness.clock.scheduledDelays.count == 1)
        harness.run.apply(delta("r-exp", seq: 11, text: "", replace: true))
        harness.run.phase = "still_working"
        _ = harness.sync(isConnected: true)
        #expect(harness.uiState.box(for: turnID)?.isConnected == true && harness.clock.scheduledDelays.count == 1)
        #expect(harness.run.pendingClearedStep == "Ready answer" && !pres.elements.isEmpty)
        harness.clock.fireLatest()
        try await TranscriptTestHost.waitUntil { (try? harness.turn(turnID).liveState?.text.isEmpty) == true }
        let expired = try harness.turn(turnID)
        let live = try #require(expired.liveState)
        #expect(pres.elements.isEmpty && pres.displayedSource == nil && expired.notices == [notice])
        #expect(live.phase == "still_working" && live.hasPendingClearedStep)
        #expect(AssistantTurnPresentation.liveSummaryText(live) == "Working…")
        harness.finish(seq: 12, message: assistantMsg("a-exp", "r-exp", "Checking repo\n\nReady answer!"))
        let finalTurn = try harness.turn(turnID)
        #expect(finalTurn.finalMessage?.content == [.text("Ready answer!")] && finalTurn.workSteps.count == 1)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func holdCancelsOnNextProseActivityClearingActivityPruneAndReset() async throws {
        var harness = HoldHarness(scope: "s1", runID: "r1", step: "First prose")
        let (turnID, pres) = try await harness.mountProse("First prose")
        defer { harness.tearDown(turnID, pres) }

        try await harness.clearAndAwaitHold(seq: 2)
        harness.run.apply(delta("r1", seq: 3, text: "Second prose"))
        _ = harness.sync()
        try await TranscriptTestHost.waitUntil { harness.clock.cancelledCount == 1 && harness.clock.activeCount == 0 }
        #expect(pres.elements.isEmpty && harness.run.stepRevision == 1)
        #expect(harness.run.clearedPreambles == ["First prose"])

        try await harness.submitProse(pres, turnID: turnID, text: "Second prose", stepRev: 1)
        let tool = ChatBlock.tool(kind: .call, callID: "c1", name: "grep", detail: "q")
        harness.run.apply(delta("r1", seq: 4, text: "", replace: true, blocks: [tool]))
        _ = harness.sync()
        #expect(harness.run.stepRevision == 2 && harness.run.clearedPreambles == ["First prose", "Second prose"])
        #expect(
            harness.run.pendingClearedStep == nil && pres.elements.isEmpty && harness.clock.scheduledDelays.count == 1)
        harness.run.apply(delta("r1", seq: 5, text: "Third prose"))
        _ = harness.sync()
        try await harness.submitProse(pres, turnID: turnID, text: "Third prose", stepRev: 2)
        try await harness.clearAndAwaitHold(seq: 6)
        harness.run.apply(delta("r1", seq: 7, text: "", replace: nil, blocks: [.thinking("Deep check")]))
        _ = harness.sync()
        try await TranscriptTestHost.waitUntil { harness.clock.cancelledCount == 2 && harness.clock.activeCount == 0 }
        #expect(pres.elements.isEmpty && harness.run.stepRevision == 3 && harness.run.pendingClearedStep == nil)
        var inv = HoldHarness(scope: "s-inv", runID: "r-inv", step: "Keep **parsed**")
        let (invID, invPres) = try await inv.mountProse("Keep **parsed**")
        defer { inv.tearDown(invID, invPres) }
        let (invToken, invElements) = (invPres.resetToken, invPres.elements)
        inv.run.apply(try invisibleThinkingDelta("r-inv", seq: 8))
        _ = inv.sync()
        try await TranscriptTestHost.waitUntil { inv.clock.activeCount == 1 }
        #expect(invPres.resetToken == invToken && invPres.elements == invElements && inv.run.stepRevision == 0)
        inv.finish(seq: 9, message: assistantMsg("m-inv", "r-inv", "Keep **parsed**"))
        try await TranscriptTestHost.waitUntil { inv.clock.cancelledCount == 1 && inv.clock.activeCount == 0 }
        #expect(invPres.resetToken == invToken && invPres.elements == invElements)
        for (index, pruneRows) in [true, false].enumerated() {
            let temp = makeSteppedReply("r-c\(index)", preambles: [], finalStep: "Prose")
            (harness.scope, harness.run, harness.chat) = ("s-c\(index)", temp, Chat(run: temp))
            _ = harness.sync()
            try await harness.clearAndAwaitHold(seq: 2)
            let before = harness.clock.cancelledCount
            if pruneRows { harness.uiState.updateRows([], isConnected: true) } else { harness.uiState.syncScope("s-x") }
            try await TranscriptTestHost.waitUntil { harness.clock.cancelledCount == before + 1 }
            #expect(harness.clock.activeCount == 0)
        }
    }

    @Test func boundaryNonOverflowAndReconciledTextCorroborationOrDiscard() throws {
        let (pre400, ans16100) = (String(repeating: "p", count: 400), String(repeating: "a", count: 16_100))
        var byteReply = clearedReply("r-bytes", preambles: [pre400], step: ans16100)
        #expect(!byteReply.preambleProjectionOverflowed && byteReply.clearedPreamblesUTF8Bytes == 400)
        #expect(byteReply.pendingClearedStep?.utf8.count == 16_100)
        byteReply.apply(terminalEvt("r-bytes", seq: 50, msg: assistantMsg("mb", "r-bytes", "\(pre400)\n\n\(ans16100)")))
        let byteOut = PendingReply(reply: byteReply).projectedFinalMessage(allowProjection: true)
        #expect(byteOut?.content == [.text(ans16100)])

        let tools16 = (0..<16).map { "Tool \($0)" }
        var toolReply = clearedReply("r-tools", preambles: tools16, step: "Clean answer")
        #expect(!toolReply.preambleProjectionOverflowed && toolReply.clearedPreambles.count == 16)
        #expect(toolReply.stepRevision == 16 && toolReply.pendingClearedStep == "Clean answer")
        toolReply.apply(
            terminalEvt(
                "r-tools", seq: 50,
                msg: assistantMsg("mt", "r-tools", (tools16 + ["Clean answer"]).joined(separator: "\n\n"))))
        let toolTurn = try firstPendingTurn(for: toolReply)
        #expect(toolTurn.finalMessage?.content == [.text("Clean answer")] && toolTurn.workSteps.count == 16)
        var discarded = makeSteppedReply("r-disc", preambles: ["Old plan"], finalStep: "")
        discarded.replaceReconciledText("Unrelated fresh text")
        #expect(discarded.pendingClearedStep == nil && discarded.clearedPreambles.isEmpty)
        #expect(discarded.stepRevision == 0 && discarded.confirmedAggregatePrefixUTF8 == nil)
        discarded.apply(delta("r-disc", seq: 10, text: " more"))
        #expect(discarded.clearedPreambles.isEmpty && discarded.stepRevision == 0)
        var corroborated = makeSteppedReply("r-corr", preambles: ["Old plan"], finalStep: "")
        corroborated.replaceReconciledText("Old plan\n\nNew trailing content")
        #expect(corroborated.pendingClearedStep == nil && corroborated.clearedPreambles == ["Old plan"])
        #expect(corroborated.stepRevision == 1 && corroborated.confirmedAggregatePrefixUTF8 == nil)
        #expect(corroborated.projectedLiveText == "Old plan\n\nNew trailing content")
    }
    @Test func terminalNegativeControlsNeverFabricateProseAndFallbackRaw() throws {
        var aborted = clearedReply("r-ab", preambles: ["Tool step"], step: "Unsaved draft")
        let abMsg = ChatMessage(role: "assistant", id: "ab1", content: [], runId: "r-ab", stopReason: "aborted")
        aborted.apply(terminalEvt("r-ab", seq: 50, state: .aborted, reason: "aborted", msg: abMsg))
        let abTurn = try firstPendingTurn(for: aborted)
        #expect(AssistantTurnPresentation.isAborted(abTurn) && abTurn.workSteps.count == 1)
        #expect(AssistantTurnPresentation.fallbackProse(for: abTurn) == nil)
        #expect(AssistantTurnPresentation.terminalProse(for: abTurn).isEmpty)
        var errored = clearedReply("r-err", preambles: ["Tool step"], step: "Draft")
        errored.apply(terminalEvt("r-err", seq: 50, state: .error, reason: "error", msg: nil, error: "Failed"))
        var errorChat = Chat()
        errorChat.recordFinishedReply(errored)
        #expect(errorChat.finishedReplies.isEmpty)
        var rewritten = clearedReply("r-rw", preambles: ["Plan"], step: "Original")
        let rwMsg = assistantMsg("rw1", "r-rw", "Plan\n\nCompletely rewritten")
        rewritten.apply(terminalEvt("r-rw", seq: 50, msg: rwMsg))
        #expect(PendingReply(reply: rewritten).projectedFinalMessage(allowProjection: true) == rwMsg)
        var matching = clearedReply("r-fb", preambles: ["Plan"], step: "Answer")
        let aggMsg = assistantMsg("fb1", "r-fb", "Plan\n\nAnswer")
        matching.apply(terminalEvt("r-fb", seq: 50, msg: aggMsg))
        var pending = PendingReply(reply: matching)
        #expect(pending.projectedFinalMessage(allowProjection: true)?.content == [.text("Answer")])
        #expect(pending.projectedFinalMessage(allowProjection: false) == aggMsg)
        pending.refreshedAfterTerminal = true
        #expect(pending.projectedFinalMessage(allowProjection: true) == aggMsg)
    }

    private func firstPendingTurn(for reply: StreamingReply) throws -> AssistantTurn {
        let items = ChatTimelineBuilder.build(messages: [], finishedReplies: [PendingReply(reply: reply)])
        guard case .assistantTurn(let turn) = items.first else { throw GatewayError.invalidResponse }
        return turn
    }
}

private func invisibleThinkingDelta(_ runID: String, seq: Int) throws -> ChatEvent {
    let raw =
        #"{"sessionKey":"s1","runId":"\#(runID)","seq":\#(seq),"state":"delta","replace":true,"#
        + #""deltaText":"","message":{"role":"assistant","content":[{"type":"thinking","thinking":" "}]}}"#
    return try JSONDecoder().decode(ChatEvent.self, from: Data(raw.utf8))
}
private func delta(
    _ id: String, seq: Int, text: String, replace: Bool? = nil, blocks: [ChatBlock]? = nil
) -> ChatEvent {
    ChatEvent(
        sessionKey: "s1", runId: id, seq: seq, state: .delta, phase: nil, deltaText: text, errorMessage: nil,
        stopReason: nil, replace: replace, message: blocks.map { ChatMessage(role: "assistant", content: $0) })
}
private func terminalEvt(
    _ id: String, seq: Int, state: ChatEvent.State = .final, reason: String = "stop",
    msg: ChatMessage?, error: String? = nil
) -> ChatEvent {
    ChatEvent(
        sessionKey: "s1", runId: id, seq: seq, state: state, phase: nil, deltaText: nil,
        errorMessage: error, stopReason: reason, replace: nil, message: msg)
}
private func assistantMsg(_ id: String, _ runID: String, _ text: String, stamp: Double? = nil) -> ChatMessage {
    ChatMessage(
        role: "assistant", id: id, content: [.text(text)], runId: runID, recordTimestampMs: stamp, stopReason: "stop")
}
private func makeSteppedReply(_ runID: String, preambles: [String], finalStep: String) -> StreamingReply {
    var reply = StreamingReply(id: runID)
    for (idx, text) in preambles.enumerated() {
        reply.apply(delta(runID, seq: idx * 2 + 1, text: text))
        reply.apply(delta(runID, seq: idx * 2 + 2, text: "", replace: true))
    }
    if !finalStep.isEmpty { reply.apply(delta(runID, seq: preambles.count * 2 + 1, text: finalStep)) }
    return reply
}
private func clearedReply(_ runID: String, preambles: [String], step: String) -> StreamingReply {
    var reply = makeSteppedReply(runID, preambles: preambles, finalStep: step)
    reply.apply(delta(runID, seq: preambles.count * 2 + 2, text: "", replace: true))
    return reply
}
