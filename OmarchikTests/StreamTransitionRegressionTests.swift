import Foundation
import Testing
import UIKit
import os

@testable import Omarchik

@Suite(.serialized)
struct StreamTransitionRegressionTests {
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func nonZeroStepRevisionRetainsParsedElementsAcrossPendingAndDirectHistory() async throws {
        for clearCount in [4, 9] {
            let liveCtx = ChatMarkdownStreamContext(
                turnID: "local:d1:assistant", replaceRevision: clearCount, stepRevision: clearCount, isLive: true
            )
            let pendingCtx = ChatMarkdownStreamContext(
                turnID: "local:d1:assistant", replaceRevision: clearCount, stepRevision: clearCount, isLive: false
            )
            let historyCtx = ChatMarkdownStreamContext(
                turnID: "local:d1:assistant", replaceRevision: 0, stepRevision: nil, isLive: false
            )
            let streamed = ChatMarkdownSource(text: "Final **answer** step \(clearCount)")
            let finalText = ChatMarkdownSource(text: "Final **answer** step \(clearCount) with more.")
            let committed = ChatMarkdownSource(text: "Final **answer** step \(clearCount) committed.")

            let pending = ChatMarkdownPresentation()
            defer { pending.cancel() }
            pending.submit(streamed, context: liveCtx)
            try await waitForCondition { !pending.elements.isEmpty }
            for (source, ctx) in [(finalText, pendingCtx), (committed, historyCtx)] {
                #expect(pending.elements(for: source, context: ctx)?.isEmpty == false)
                pending.submit(source, context: ctx)
                #expect(pending.elements(for: source, context: ctx)?.isEmpty == false && !pending.elements.isEmpty)
            }
            try await waitForCondition { pending.displayedSource == committed && pending.displayedIsSettled }

            let direct = ChatMarkdownPresentation()
            defer { direct.cancel() }
            direct.submit(streamed, context: liveCtx)
            try await waitForCondition { !direct.elements.isEmpty }
            #expect(direct.elements(for: committed, context: historyCtx)?.isEmpty == false)
            direct.submit(committed, context: historyCtx)
            #expect(direct.elements(for: committed, context: historyCtx)?.isEmpty == false && !direct.elements.isEmpty)
            try await waitForCondition { direct.displayedSource == committed && direct.displayedIsSettled }
        }
    }

    @Test func wireVariantsProjectPlainAndLiveAggregateReplies() {
        // 1. Empty clear -> stream answer -> plain final.
        var plain = makeMultiStepReply(runID: "r-plain", preambles: ["Checking files..."], finalStep: "Plain **ok**")
        let plainFinal = ChatMessage(role: "assistant", id: "m1", content: [.text("Plain **ok**!")], runId: "r-plain")
        plain.apply(finalEvent("r-plain", seq: 20, message: plainFinal))
        let plainOut = PendingReply(reply: plain).projectedFinalMessage(allowProjection: true)
        #expect(plainOut?.content == [.text("Plain **ok**!")])

        var agg = makeMultiStepReply(runID: "r-live", preambles: ["Step 1", "Step 2"], finalStep: "Answer")
        agg.apply(deltaEvent("r-live", seq: 20, text: "Step 1\n\nStep 2\n\nAnswer part", replace: true))
        #expect(agg.text == "Step 1\n\nStep 2\n\nAnswer part" && agg.projectedLiveText == "Answer part")
        agg.apply(deltaEvent("r-live", seq: 21, text: " two"))
        #expect(agg.projectedLiveText == "Answer part two")
        let aggFinal = ChatMessage(
            role: "assistant", id: "m2", content: [.text("Step 1\n\nStep 2\n\nAnswer part two.")], runId: "r-live"
        )
        agg.apply(finalEvent("r-live", seq: 22, message: aggFinal))
        let aggOut = PendingReply(reply: agg).projectedFinalMessage(allowProjection: true)
        #expect(aggOut?.content == [.text("Answer part two.")])
    }

    @Test func wireVariantsProjectSingleAndMultiBlockAggregateFinals() {
        var single = makeMultiStepReply(runID: "r-single", preambles: ["Plan A", "Plan B"], finalStep: "Result")
        let singleMsg = ChatMessage(
            role: "assistant", id: "m3", content: [.text("Plan A\n\nPlan B\n\nResult complete")], runId: "r-single"
        )
        single.apply(finalEvent("r-single", seq: 20, message: singleMsg))
        let singleOut = PendingReply(reply: single).projectedFinalMessage(allowProjection: true)
        #expect(single.finalMessage == singleMsg && singleOut?.content == [.text("Result complete")])

        var multi = makeMultiStepReply(runID: "r-multi", preambles: ["Tool one", "Tool two"], finalStep: "Here")
        let img = ChatBlock.remoteImage("media://inbound/chart.png")
        let tool = ChatBlock.tool(kind: .call, callID: "c1", name: "read", detail: "a.swift")
        let multiMsg = ChatMessage(
            role: "assistant", id: "m-img-owner",
            content: [.thinking("plan"), .text("Tool one"), tool, .text("Tool two"), .text("Here is **data**"), img],
            runId: "r-multi", stopReason: "stop"
        )
        multi.apply(finalEvent("r-multi", seq: 20, message: multiMsg))
        let items = ChatTimelineBuilder.build(messages: [], finishedReplies: [PendingReply(reply: multi)])
        guard case .assistantTurn(let turn) = items.first else {
            Issue.record("Expected projected assistant turn")
            return
        }
        #expect(turn.workSteps.count == 2 && turn.finalMessage?.content == [.text("Here is **data**"), img])
        #expect(turn.messageID(forRemoteImage: "media://inbound/chart.png") == "m-img-owner")
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func genuineEmptyClearInvalidatesPrimaryProseAfterHoldAndNeverResurrects() async throws {
        let clock = ControlledFlushClock()
        let uiState = ChatTranscriptUIState(holdSleep: clock.sleep)
        defer { clock.cancelAll() }
        var run = StreamingReply(id: "r1")
        run.apply(deltaEvent("r1", seq: 1, text: "Checking **files**"))
        var chat = Chat(messages: [ChatMessage(role: "user", id: "u1", content: [.text("Prompt")])], run: run)
        let turnID = try #require(uiState.syncTimeline(scopeKey: "s1", chat: chat, isConnected: true).last)
        let proseKey = ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0")
        let presentation = uiState.retainMarkdownPresentation(for: proseKey)
        defer { uiState.releaseMarkdownPresentation(for: proseKey, matching: presentation) }

        let step0Ctx = ChatMarkdownStreamContext(turnID: turnID, replaceRevision: 0, stepRevision: 0, isLive: true)
        presentation.submit(.init(text: "Checking **files**"), context: step0Ctx)
        try await waitForCondition { !presentation.elements.isEmpty }

        run.apply(deltaEvent("r1", seq: 2, text: "", replace: true))
        chat.run = run
        _ = uiState.syncTimeline(scopeKey: "s1", chat: chat, isConnected: true)
        try await waitForCondition { clock.activeCount == 1 }
        #expect(!presentation.elements.isEmpty)
        clock.fireLatest()
        try await waitForCondition { presentation.elements.isEmpty && presentation.displayedSource == nil }
        let step1Ctx = ChatMarkdownStreamContext(turnID: turnID, replaceRevision: 1, stepRevision: 1, isLive: true)
        #expect(presentation.elements(for: .init(text: "Checking **files** again"), context: step1Ctx) == nil)
    }

    @MainActor
    @Test func negativeControlsOverflowRewriteHistoryErrorAndUncommittedRefresh() {
        var rewrite = makeMultiStepReply(runID: "r-rw", preambles: ["Summary"], finalStep: "Corrected")
        rewrite.apply(deltaEvent("r-rw", seq: 10, text: "Summary\n\nRevised conclusion", replace: true))
        #expect(
            rewrite.confirmedAggregatePrefixUTF8 == nil && rewrite.projectedLiveText == "Summary\n\nRevised conclusion")
        var rewriteFinal = makeMultiStepReply(runID: "r-rw2", preambles: ["Summary"], finalStep: "Corrected")
        let rwMsg = ChatMessage(
            role: "assistant", id: "rw-1", content: [.text("Summary\n\nRevised conclusion")], runId: "r-rw2"
        )
        rewriteFinal.apply(finalEvent("r-rw2", seq: 10, message: rwMsg))
        #expect(PendingReply(reply: rewriteFinal).projectedFinalMessage(allowProjection: true) == rwMsg)

        var countOverflow = makeMultiStepReply(
            runID: "r-cnt", preambles: (0..<17).map { "Step \($0)" }, finalStep: "Answer"
        )
        let cntMsg = ChatMessage(role: "assistant", id: "c1", content: [.text("Step 0\n\nAnswer")], runId: "r-cnt")
        countOverflow.apply(finalEvent("r-cnt", seq: 99, message: cntMsg))
        #expect(countOverflow.preambleProjectionOverflowed)
        #expect(PendingReply(reply: countOverflow).projectedFinalMessage(allowProjection: true) == cntMsg)
        let byteOverflow = makeMultiStepReply(
            runID: "r-bytes", preambles: [String(repeating: "x", count: 16_400)], finalStep: "Answer"
        )
        #expect(byteOverflow.preambleProjectionOverflowed)
        assertHistoryFallbackRebuildsUIState()
    }

    @MainActor
    private func assertHistoryFallbackRebuildsUIState() {
        var reply = makeMultiStepReply(runID: "r-fb", preambles: ["Preamble"], finalStep: "Answer")
        let rawFinal = ChatMessage(role: "assistant", id: "fb1", content: [.text("Preamble\n\nAnswer")], runId: "r-fb")
        reply.apply(finalEvent("r-fb", seq: 20, message: rawFinal))
        var chat = Chat()
        chat.finishedReplies = [PendingReply(reply: reply)]

        let uiState = ChatTranscriptUIState()
        let ids = uiState.syncTimeline(scopeKey: "s", chat: chat, isConnected: true)
        let initialBuilds = uiState.structuralBuildCount
        #expect(turnFinalContent(uiState, ids.first) == [.text("Answer")])

        chat.historyError = "Refresh failed"
        _ = uiState.syncTimeline(scopeKey: "s", chat: chat, isConnected: true)
        #expect(uiState.structuralBuildCount == initialBuilds + 1)
        #expect(turnFinalContent(uiState, ids.first) == [.text("Preamble\n\nAnswer")])

        chat.historyError = nil
        chat.finishedReplies[0].refreshedAfterTerminal = true
        _ = uiState.syncTimeline(scopeKey: "s", chat: chat, isConnected: true)
        #expect(uiState.structuralBuildCount == initialBuilds + 2)
        #expect(turnFinalContent(uiState, ids.first) == [.text("Preamble\n\nAnswer")])
    }

    @MainActor
    private func turnFinalContent(_ uiState: ChatTranscriptUIState, _ id: String?) -> [ChatBlock]? {
        guard let id, case .assistantTurn(let turn) = uiState.box(for: id)?.item else { return nil }
        return turn.finalMessage?.content
    }

    @Test func multiBlockUnclosedFenceIsolationAndRepeatedBlocksPreserved() async {
        var reply = makeMultiStepReply(runID: "r-iso", preambles: ["Step 1"], finalStep: "```swift\nlet x = 1")
        let finalMsg = ChatMessage(
            role: "assistant", id: "iso1",
            content: [
                .text("Step 1"), .text("```swift\nlet x = 1"), .text("Second **bold**"), .text("Second **bold**")
            ],
            runId: "r-iso", stopReason: "stop"
        )
        reply.apply(finalEvent("r-iso", seq: 20, message: finalMsg))
        let projected = PendingReply(reply: reply).projectedFinalMessage(allowProjection: true)
        #expect(
            projected?.content == [.text("```swift\nlet x = 1"), .text("Second **bold**"), .text("Second **bold**")]
        )

        let block0 = await ChatMarkdownParser.shared.parse(.init(text: "```swift\nlet x = 1"), authoritative: true)
        let block1 = await ChatMarkdownParser.shared.parse(.init(text: "Second **bold**"), authoritative: true)
        #expect(block0.first?.kind == .code("let x = 1", language: "swift"))
        if case .paragraph(let text) = block1.first?.kind {
            #expect(text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        } else {
            Issue.record("Expected independent parsed paragraph for block 1")
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func nilContextCompatibilityAndIdentityGuardedMarkdownRelease() async throws {
        let standalone = ChatMarkdownPresentation()
        defer { standalone.cancel() }
        standalone.submit(.init(text: "Alpha"))
        try await waitForCondition { standalone.displayedSource?.text == "Alpha" }
        #expect(standalone.elements(for: .init(text: "Beta")) == nil)
        standalone.submit(.init(text: "Beta"))
        #expect(standalone.elements.isEmpty)

        let state = ChatTranscriptUIState()
        let key = ChatTranscriptUIState.scopedKey(rowID: "r1", child: "prose-0")
        let oldPresentation = state.retainMarkdownPresentation(for: key)
        state.reset()
        let newPresentation = state.retainMarkdownPresentation(for: key)
        let secondMount = state.retainMarkdownPresentation(for: key)
        #expect(newPresentation !== oldPresentation && secondMount === newPresentation)
        newPresentation.submit(.init(text: "Fresh **content**"))
        state.releaseMarkdownPresentation(for: key, matching: oldPresentation)
        state.releaseMarkdownPresentation(for: key, matching: secondMount)
        try await waitForCondition {
            newPresentation.displayedSource?.text == "Fresh **content**" && !newPresentation.elements.isEmpty
        }
        state.releaseMarkdownPresentation(for: key, matching: newPresentation)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func coalescedStepAdvanceInvalidatesObservationAndRendersWithoutExtraEvent() async throws {
        let presentation = ChatMarkdownPresentation()
        defer { presentation.cancel() }
        presentation.submit(
            .init(text: "Step **zero**"),
            context: .init(turnID: "t1", replaceRevision: 0, stepRevision: 0, isLive: true))
        try await waitForCondition { !presentation.elements.isEmpty }

        let step1 = ChatMarkdownStreamContext(turnID: "t1", replaceRevision: 1, stepRevision: 1, isLive: true)
        let step1Source = ChatMarkdownSource(text: "Step **one** single delta")
        let invalidated = OSAllocatedUnfairLock(initialState: false)
        let mismatch = withObservationTracking {
            presentation.elements(for: step1Source, context: step1)
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        #expect(mismatch == nil)
        presentation.submit(step1Source, context: step1)
        try await waitForCondition { invalidated.withLock { $0 } && presentation.displayedSource == step1Source }
        #expect(!presentation.elements.isEmpty)

        // Coalesced empty clear + first delta of next step also invalidates prose-0 in UIState.
        let uiState = ChatTranscriptUIState()
        var chat = Chat(messages: [ChatMessage(role: "user", id: "u1", content: [.text("Go")])])
        var run = StreamingReply(id: "r-coal")
        run.apply(deltaEvent("r-coal", seq: 1, text: "First step"))
        chat.run = run
        let turnID = try #require(uiState.syncTimeline(scopeKey: "s1", chat: chat, isConnected: true).last)
        let proseKey = ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0")
        let hosted = uiState.retainMarkdownPresentation(for: proseKey)
        defer { uiState.releaseMarkdownPresentation(for: proseKey, matching: hosted) }
        hosted.submit(
            .init(text: "First step"), context: .init(turnID: turnID, replaceRevision: 0, stepRevision: 0, isLive: true)
        )
        try await waitForCondition { !hosted.elements.isEmpty }

        run.apply(deltaEvent("r-coal", seq: 2, text: "", replace: true))
        run.apply(deltaEvent("r-coal", seq: 3, text: "Second **step**"))
        chat.run = run
        _ = uiState.syncTimeline(scopeKey: "s1", chat: chat, isConnected: true)
        #expect(hosted.elements.isEmpty && hosted.displayedSource == nil)
    }

    @MainActor
    @Test func reconnectSuffixMergeClearsStaleOffsetAndPrefixExtensionRetainsIt() {
        var reply = makeMultiStepReply(runID: "r-rec", preambles: ["Plan"], finalStep: "Answer")
        reply.apply(deltaEvent("r-rec", seq: 10, text: "Plan\n\nAnswer", replace: true))
        #expect(reply.confirmedAggregatePrefixUTF8 == 6 && reply.projectedLiveText == "Answer")

        let active = ChatHistory.ActiveRun(runId: "r-rec", text: "Earlier\n\nPlan\n\nAnswer", sessionAbortable: nil)
        var chat = Chat(run: reply)
        chat.reconcileRun(active)
        #expect(chat.run?.text == active.text && chat.run?.confirmedAggregatePrefixUTF8 == nil)
        #expect(chat.run?.projectedLiveText == active.text)

        var prefixChat = Chat(run: reply)
        prefixChat.reconcileRun(.init(runId: "r-rec", text: "Plan\n\nAnswer extended", sessionAbortable: nil))
        #expect(prefixChat.run?.confirmedAggregatePrefixUTF8 == 6)
        #expect(prefixChat.run?.projectedLiveText == "Answer extended")

        let store = ChatStore(gateway: GatewayClient(credentials: TestCredentials()), diagnostics: SilentDiagnostics())
        var syncChat = Chat(run: reply)
        let runAtRequest = reply
        syncChat.run?.apply(deltaEvent("r-rec", seq: 11, text: " tail"))
        _ = store.reconcileHistory(
            &syncChat, activeRun: active, runAtRequest: runAtRequest, reconcileRun: true, requestEpoch: 2
        )
        #expect(
            syncChat.run?.text == "Earlier\n\nPlan\n\nAnswer tail" && syncChat.run?.confirmedAggregatePrefixUTF8 == nil)
        #expect(syncChat.run?.projectedLiveText == "Earlier\n\nPlan\n\nAnswer tail")

        // Unconfirmed nil-offset step after empty clear confirms preamble on reconnect merge.
        let unconfirmed = makeMultiStepReply(runID: "r-unconf", preambles: ["Plan"], finalStep: "Answer")
        #expect(unconfirmed.confirmedAggregatePrefixUTF8 == nil)
        var mergeChat = Chat(run: unconfirmed)
        mergeChat.run?.apply(deltaEvent("r-unconf", seq: 11, text: " tail"), linkEpoch: 2)
        let histActive = ChatHistory.ActiveRun(runId: "r-unconf", text: "Plan\n\nAnswer", sessionAbortable: nil)
        _ = store.reconcileHistory(
            &mergeChat, activeRun: histActive, runAtRequest: unconfirmed, reconcileRun: true, requestEpoch: 2
        )
        #expect(mergeChat.run?.text == "Plan\n\nAnswer tail" && mergeChat.run?.confirmedAggregatePrefixUTF8 == 6)
        #expect(mergeChat.run?.projectedLiveText == "Answer tail")

        // Genuinely empty visible step retains raw fallback without corroborating step prose.
        var emptyStep = makeMultiStepReply(runID: "r-empty", preambles: ["Plan"], finalStep: "")
        emptyStep.replaceReconciledText("Plan\n\nAnswer")
        #expect(emptyStep.confirmedAggregatePrefixUTF8 == nil && emptyStep.projectedLiveText == "Plan\n\nAnswer")
    }

    @Test func multiStepPendingReplyCarriesClearedPreamblesUntilFallback() {
        var reply = makeMultiStepReply(
            runID: "r-step", preambles: ["Checking repo", "Running tests"], finalStep: "Done")
        let finalMsg = ChatMessage(
            role: "assistant", id: "m-step", content: [.text("Done!")],
            runId: "r-step", recordTimestampMs: 15_000, stopReason: "stop"
        )
        reply.apply(finalEvent("r-step", seq: 20, message: finalMsg))
        let user = ChatMessage(
            role: "user", id: "u1", content: [.text("Check")], timestamp: 10_000, idempotencyKey: "r-step:user")

        let projected = ChatTimelineBuilder.build(
            messages: [user], finishedReplies: [PendingReply(reply: reply)], allowPendingProjection: true)
        if case .assistantTurn(let pendingTurn) = projected.last {
            #expect(pendingTurn.summaryLabel == "Worked for 5s" && pendingTurn.workSteps.count == 2)
        } else {
            Issue.record("Expected pending assistant turn")
        }

        let errItems = ChatTimelineBuilder.build(
            messages: [user], finishedReplies: [PendingReply(reply: reply)], allowPendingProjection: false)
        if case .assistantTurn(let errorTurn) = errItems.last {
            #expect(errorTurn.summaryLabel == nil && errorTurn.workSteps.isEmpty)
        } else {
            Issue.record("Expected error-fallback assistant turn")
        }
        var refreshedPending = PendingReply(reply: reply)
        refreshedPending.refreshedAfterTerminal = true
        let refItems = ChatTimelineBuilder.build(
            messages: [user], finishedReplies: [refreshedPending], allowPendingProjection: true)
        if case .assistantTurn(let refreshedTurn) = refItems.last {
            #expect(refreshedTurn.summaryLabel == nil && refreshedTurn.workSteps.isEmpty)
        } else {
            Issue.record("Expected refreshed-fallback assistant turn")
        }
    }
}

private func deltaEvent(_ runID: String, seq: Int, text: String, replace: Bool? = nil) -> ChatEvent {
    ChatEvent(
        sessionKey: "s", runId: runID, seq: seq, state: .delta, phase: nil, deltaText: text,
        errorMessage: nil, stopReason: nil, replace: replace, message: nil
    )
}

private func finalEvent(_ runID: String, seq: Int, message: ChatMessage) -> ChatEvent {
    ChatEvent(
        sessionKey: "s", runId: runID, seq: seq, state: .final, phase: nil, deltaText: nil,
        errorMessage: nil, stopReason: "stop", replace: nil, message: message
    )
}

private func makeMultiStepReply(runID: String, preambles: [String], finalStep: String) -> StreamingReply {
    var reply = StreamingReply(id: runID)
    var seq = 1
    for text in preambles {
        reply.apply(deltaEvent(runID, seq: seq, text: text))
        reply.apply(deltaEvent(runID, seq: seq + 1, text: "", replace: true))
        seq += 2
    }
    if !finalStep.isEmpty { reply.apply(deltaEvent(runID, seq: seq, text: finalStep)) }
    return reply
}

@MainActor
private func waitForCondition(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() {
        if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
        try await Task.sleep(for: .milliseconds(10))
    }
}
