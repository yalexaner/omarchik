import Foundation
import Testing
import UIKit

@testable import Omarchik

@MainActor
struct PreambleSettleRegressionTests {
    @Test func overlayOnlyPostClearAggregateAndReconcileNeverDuplicatePreamble() throws {
        // 1. Wire sequence: delta "Plan" -> empty replace -> aggregate replace "Plan\n\nAnswer" -> final.
        var wire = StreamingReply(id: "r-wire")
        wire.apply(TranscriptTestHost.makeDeltaEvent("r-wire", seq: 1, text: "Plan"))
        wire.apply(TranscriptTestHost.makeDeltaEvent("r-wire", seq: 2, text: "", replace: true))
        wire.apply(TranscriptTestHost.makeDeltaEvent("r-wire", seq: 3, text: "Plan\n\nAnswer", replace: true))
        #expect(wire.confirmedAggregatePrefixUTF8 == nil && wire.projectedLiveText == "Plan\n\nAnswer")
        let aggMsg = ChatMessage(
            role: "assistant", id: "m-wire", content: [.text("Plan\n\nAnswer")], runId: "r-wire", stopReason: "stop"
        )
        wire.apply(TranscriptTestHost.makeFinalEvent("r-wire", seq: 4, message: aggMsg))
        let wireTurn = try settledPendingTurn(for: wire)
        #expect(wireTurn.finalMessage?.content == [.text("Plan\n\nAnswer")])
        #expect(wireTurn.workSteps.isEmpty && wireTurn.summaryLabel == nil)

        // 2. Active-history reconciliation after empty clear -> final also never duplicates "Plan".
        var reconciled = StreamingReply(id: "r-rec")
        reconciled.apply(TranscriptTestHost.makeDeltaEvent("r-rec", seq: 1, text: "Plan"))
        reconciled.apply(TranscriptTestHost.makeDeltaEvent("r-rec", seq: 2, text: "", replace: true))
        reconciled.replaceReconciledText("Plan\n\nAnswer")
        #expect(reconciled.confirmedAggregatePrefixUTF8 == nil && reconciled.projectedLiveText == "Plan\n\nAnswer")
        let recMsg = ChatMessage(
            role: "assistant", id: "m-rec", content: [.text("Plan\n\nAnswer")], runId: "r-rec", stopReason: "stop"
        )
        reconciled.apply(TranscriptTestHost.makeFinalEvent("r-rec", seq: 3, message: recMsg))
        let recTurn = try settledPendingTurn(for: reconciled)
        #expect(recTurn.finalMessage?.content == [.text("Plan\n\nAnswer")])
        #expect(recTurn.workSteps.isEmpty && recTurn.summaryLabel == nil)
    }

    @Test func rewriteFinalAbortedFallbackAndPartialOverlapKeepSinglePreambleDisplay() throws {
        // 1. rewriteFinal keeps raw finalMessage and suppresses duplicate "Summary" narration.
        var rewrite = StreamingReply(id: "r-rw")
        rewrite.apply(TranscriptTestHost.makeDeltaEvent("r-rw", seq: 1, text: "Summary"))
        rewrite.apply(TranscriptTestHost.makeDeltaEvent("r-rw", seq: 2, text: "", replace: true))
        rewrite.apply(TranscriptTestHost.makeDeltaEvent("r-rw", seq: 3, text: "Corrected"))
        let rwMsg = ChatMessage(
            role: "assistant", id: "m-rw", content: [.text("Summary\n\nRevised conclusion")],
            runId: "r-rw", stopReason: "stop"
        )
        rewrite.apply(TranscriptTestHost.makeFinalEvent("r-rw", seq: 4, message: rwMsg))
        let rwTurn = try settledPendingTurn(for: rewrite)
        #expect(rwTurn.finalMessage?.content == [.text("Summary\n\nRevised conclusion")])
        #expect(rwTurn.workSteps.isEmpty && rwTurn.summaryLabel == nil)

        // 2. Empty-final .aborted turn falling back to unstripped live.text suppresses duplicate "Plan".
        var aborted = StreamingReply(id: "r-ab")
        aborted.apply(TranscriptTestHost.makeDeltaEvent("r-ab", seq: 1, text: "Plan"))
        aborted.apply(TranscriptTestHost.makeDeltaEvent("r-ab", seq: 2, text: "", replace: true))
        aborted.apply(TranscriptTestHost.makeDeltaEvent("r-ab", seq: 3, text: "Plan\n\nPartial", replace: true))
        aborted.apply(
            ChatEvent(
                sessionKey: "s1", runId: "r-ab", seq: 4, state: .aborted, phase: nil, deltaText: nil,
                errorMessage: nil, stopReason: "aborted", replace: nil, message: nil
            ))
        let abTurn = try settledPendingTurn(for: aborted)
        #expect(AssistantTurnPresentation.fallbackProse(for: abTurn) == "Plan\n\nPartial")
        #expect(abTurn.workSteps.isEmpty && abTurn.summaryLabel == nil)

        // 3. Partial overlap keeps unshown preamble only; same-line prefix keeps preamble in workSteps.
        #expect(
            PreambleProjection.unshownPreambles(["Step 1", "Step 2"], in: [.text("Step 2\n\nAnswer")]) == ["Step 1"]
        )
        #expect(
            PreambleProjection.unshownPreambles(["Checking files"], in: [.text("Checking files passed.")])
                == ["Checking files"]
        )
    }

    private func settledPendingTurn(for reply: StreamingReply) throws -> AssistantTurn {
        let items = ChatTimelineBuilder.build(messages: [], finishedReplies: [PendingReply(reply: reply)])
        guard case .assistantTurn(let turn) = items.first else { throw GatewayError.invalidResponse }
        return turn
    }
}

extension TranscriptDeviceLayoutTests {
    @Test @MainActor func didChangeBeforeBoundsExpansionAndKeyboardOpenAttachPreserveAnchor() async throws {
        let mountedHost = TranscriptTestHost.make(initialHeight: 394)
        defer { mountedHost.tearDown() }
        mountedHost.controller.updateWindowKeyboardTracking()
        #expect(
            mountedHost.controller.keyboardState.isLayoutShortened
                && mountedHost.controller.keyboardState.isVisibleOrTransitioning)
        #expect((mountedHost.controller.keyboardState.restingBoundsHeight ?? 0) >= 699)

        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat()
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        host.openKeyboard()

        let reply = (1...14).map { "Short reply line \($0) filling keyboard viewport." }.joined(separator: "\n")
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two early didChange", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        chat.messages.append(
            ChatMessage(role: "assistant", id: "a2", content: [.text(reply)], runId: "d2", stopReason: "stop"))
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        let offsetBeforeHide = listView.contentOffset.y

        host.postWillChange(from: 306, to: 0)
        #expect(controller.bottomReserveInset > 100 && listView.contentInset.bottom > 100)
        host.postDidChange(to: 0)
        try await host.awaitFullySettled()
        #expect(controller.keyboardState.isLayoutShortened && controller.sendAnchor?.rowID == turn2.presentationID)
        #expect(controller.bottomReserveInset > 100 && (controller.keyboardState.restingBoundsHeight ?? 0) >= 699)

        host.setHeight(700)
        #expect(abs(listView.contentOffset.y - offsetBeforeHide) <= 1.0)
        try await host.awaitFullySettled()
        #expect(controller.sendAnchor?.rowID == turn2.presentationID && controller.bottomReserveInset > 100)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func transientlyTallLivePreambleClearPreservesTurnTwoAnchorOffset() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat()
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two multi-tool prompt", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        var run = StreamingReply(id: "d2")
        let tallPreamble = (1...24).map { "Temporary tool preamble line \($0) growing tall." }.joined(separator: "\n")
        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 1, text: tallPreamble))
        chat.run = run
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        let turnID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil { markdown.displayedSource?.text == tallPreamble }
        try await host.awaitFullySettled()

        host.postWillChange(from: 306, to: 0)
        host.setHeight(700)
        host.postDidChange(to: 0)
        try await host.awaitFullySettled()
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 2, text: "", replace: true))
        chat.run = run
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        let shortFinal = ChatMessage(
            role: "assistant", id: "a2", content: [.text("Short final.")], runId: "d2", stopReason: "stop")
        run.apply(TranscriptTestHost.makeFinalEvent("d2", seq: 3, message: shortFinal))
        chat.run = nil
        chat.messages.append(shortFinal)
        host.apply(chat: chat)
        try await TranscriptTestHost.waitUntil {
            markdown.displayedSource?.text == "Short final." && markdown.displayedIsSettled
        }
        try await host.awaitFullySettled()
        listView.layoutIfNeeded()
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func coalescedTallLiveClearAndShortFinalPreservesTurnTwoAnchorOffset() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat()
        host.apply(chat: chat)
        try await host.awaitFullySettled()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two direct short final", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        var run = StreamingReply(id: "d2")
        let tallPreamble = (1...24).map { "Tall live preamble line \($0) filling resting viewport." }.joined(
            separator: "\n")
        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 1, text: tallPreamble))
        chat.run = run
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        let turnID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return markdown.displayedSource?.text == tallPreamble
                && (try? TranscriptTestHost.rowHeight(rowID: turnID, in: controller)) ?? 0 > 350
        }
        try await host.awaitFullySettled()
        let tallHeight = try TranscriptTestHost.rowHeight(rowID: turnID, in: controller)
        let tallTopOffset = try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)
        #expect(tallHeight > 350 && abs(tallTopOffset - 12) <= 1.0)

        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 2, text: "", replace: true))
        let shortFinal = ChatMessage(
            role: "assistant", id: "a2", content: [.text("Short final.")], runId: "d2", stopReason: "stop")
        run.apply(TranscriptTestHost.makeFinalEvent("d2", seq: 3, message: shortFinal))
        chat.run = nil
        chat.messages.append(shortFinal)
        host.apply(chat: chat)
        #expect(controller.sendAnchor?.rowID == turn2.presentationID)

        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            let height = (try? TranscriptTestHost.rowHeight(rowID: turnID, in: controller)) ?? tallHeight
            return markdown.displayedSource?.text == "Short final." && markdown.displayedIsSettled
                && height < tallHeight - 200
        }
        try await host.awaitFullySettled()
        listView.layoutIfNeeded()
        #expect((try TranscriptTestHost.rowHeight(rowID: turnID, in: controller)) < tallHeight - 200)
        #expect(controller.sendAnchor?.rowID == turn2.presentationID && controller.bottomReserveInset > 100)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func explicitUserBubbleAndDisclosureResizesReconcileAnchoredTurnTwoReserve() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let (userRowID, turnID) = try await mountAnchoredCollapsibleTurnTwo(on: host, listView: listView)
        let userCellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: userRowID)
        let turnCellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: turnID)
        let (initialReserve, initialAnchorOffset) = (controller.bottomReserveInset, listView.contentOffset.y)
        #expect(initialReserve > 150)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: userRowID, in: controller)) - 12) <= 1.0)

        // (a1/b1) User bubble expand reduces reserve immediately; collapse preflights and holds 12-pt anchor.
        controller.animateUserBubbleResize(rowID: userCellID)
        try assertExpandedReserveMatchesMeasured(
            controller: controller, listView: listView, userRowID: userRowID, initialReserve: initialReserve)
        try assertCollapsePreflightsAndHoldsAnchor(
            host: host, userRowID: userRowID, initialReserve: initialReserve, initialAnchorOffset: initialAnchorOffset
        ) { controller.animateUserBubbleResize(rowID: userCellID) }

        // (a2/b2) Disclosure expand reduces reserve immediately; collapse preflights and holds 12-pt anchor.
        controller.animateRowResize(rowID: turnCellID) { state.toggleCompletedExpanded(turnID: turnID) }
        try assertExpandedReserveMatchesMeasured(
            controller: controller, listView: listView, userRowID: userRowID, initialReserve: initialReserve)
        try assertCollapsePreflightsAndHoldsAnchor(
            host: host, userRowID: userRowID, initialReserve: initialReserve, initialAnchorOffset: initialAnchorOffset
        ) { controller.animateRowResize(rowID: turnCellID) { state.toggleCompletedExpanded(turnID: turnID) } }
    }

    @MainActor
    private func mountAnchoredCollapsibleTurnTwo(
        on host: TranscriptTestHost, listView: UICollectionView
    ) async throws -> (userRowID: String, turnID: String) {
        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 10)
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        let longPrompt = (1...24).map { "Collapsible Turn 2 prompt line \($0) with enough detail to grow tall." }
            .joined(separator: "\n")
        let longThinking = (1...22).map { "Detailed work step \($0) expanding assistant disclosure height." }
            .joined(separator: "\n")
        let turn2 = LocalUserTurn(draftID: "d2", text: longPrompt, imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(longPrompt)], idempotencyKey: "d2:user"),
            ChatMessage(
                role: "assistant", id: "a2", content: [.thinking(longThinking), .text("Brief final.")],
                runId: "d2", stopReason: "stop"
            )
        ]
        chat.localTurns = []
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        listView.layoutIfNeeded()
        return (turn2.presentationID, try #require(host.controller.lastItemIDs.last))
    }

    @MainActor
    private func assertExpandedReserveMatchesMeasured(
        controller: ChatTranscriptViewController, listView: UICollectionView,
        userRowID: String, initialReserve: CGFloat
    ) throws {
        listView.layoutIfNeeded()
        let measured = try #require(controller.measuredSendTarget(rowID: userRowID, in: listView))
        #expect(controller.bottomReserveInset < initialReserve - 150)
        #expect(abs(controller.bottomReserveInset - measured.neededReserve) <= 1.0)
        let viewport = controller.currentViewport(listView)
        let expectedMax = max(viewport.targetOffsetForRealBottom, measured.targetOffset)
        #expect(abs(viewport.maximumOffsetY - expectedMax) <= 1.5)
    }

    @MainActor
    private func assertCollapsePreflightsAndHoldsAnchor(
        host: TranscriptTestHost, userRowID: String, initialReserve: CGFloat,
        initialAnchorOffset: CGFloat, collapse: () -> Void
    ) throws {
        let controller = host.controller
        let listView = try #require(controller.collectionView)
        var maxDrift: CGFloat = 0
        let observer = listView.observe(\.contentOffset, options: [.new]) { _, change in
            guard let offsetY = change.newValue?.y else { return }
            MainActor.assumeIsolated { maxDrift = max(maxDrift, abs(offsetY - initialAnchorOffset)) }
        }
        collapse()
        observer.invalidate()
        listView.layoutIfNeeded()
        let measured = try #require(controller.measuredSendTarget(rowID: userRowID, in: listView))
        #expect(maxDrift <= 1.0 && abs(controller.bottomReserveInset - measured.neededReserve) <= 1.0)
        #expect(abs(controller.bottomReserveInset - initialReserve) <= 1.5)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: userRowID, in: controller)) - 12) <= 1.0)
    }
}
