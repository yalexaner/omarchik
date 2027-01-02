import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TranscriptDisclosuresAndBubblesTests {
    @Test func liveRetainedStepsChronologyAndInlineCleanup() {
        var alternating = StreamingReply(id: "r-alt")
        alternating.apply(delta("r-alt", seq: 1, text: "", blocks: [.thinking("First **thought**")]))
        alternating.apply(delta("r-alt", seq: 2, text: "", replace: true))
        #expect(
            AssistantTurnPresentation.liveSummaryText(alternating.liveTurnState(activeOnly: true)) == "First thought")

        alternating.apply(delta("r-alt", seq: 3, text: "Inspecting `Config.swift`\nSecond line"))
        alternating.apply(delta("r-alt", seq: 4, text: "", replace: true))
        let afterNarration = alternating.liveTurnState(activeOnly: true)
        #expect(afterNarration.liveRetainedSteps.map(\.kind) == [.thinking, .narration])
        #expect(AssistantTurnPresentation.liveSummaryText(afterNarration) == "Inspecting Config.swift")
        let activeTurn = AssistantTurn(
            id: "run:r-alt", runId: "r-alt", workSteps: [], finalMessage: nil,
            liveState: afterNarration, summaryLabel: nil)
        #expect(AssistantTurnPresentation.canExpandLive(activeTurn, live: afterNarration))

        alternating.apply(delta("r-alt", seq: 5, text: "", blocks: [.thinking("Second **thought**")]))
        alternating.apply(delta("r-alt", seq: 6, text: "", replace: true))
        let afterSecondThought = alternating.liveTurnState(activeOnly: true)
        #expect(afterSecondThought.liveRetainedSteps.map(\.kind) == [.thinking, .narration, .thinking])
        #expect(AssistantTurnPresentation.liveSummaryText(afterSecondThought) == "Second thought")

        let workingOnly = LiveTurnState(
            runId: "r-work", phase: "starting_model", text: "", activityBlocks: [], endState: nil, stepRevision: 1)
        #expect(AssistantTurnPresentation.liveSummaryText(workingOnly) == "Working…")
    }

    @Test func mixedNarrationAndThinkingIntervalPreservesArrivalOrderAcrossClear() {
        // (a) Narration -> thinking-only -> empty replace keeps the newer thought last.
        var narrationThenThought = StreamingReply(id: "r-nt")
        narrationThenThought.apply(delta("r-nt", seq: 1, text: "Checking logs"))
        narrationThenThought.apply(delta("r-nt", seq: 2, text: "", blocks: [.thinking("Evaluating root cause")]))
        narrationThenThought.apply(delta("r-nt", seq: 3, text: "", replace: true))
        let liveNT = narrationThenThought.liveTurnState(activeOnly: true)
        #expect(liveNT.liveRetainedSteps.map(\.kind) == [.narration, .thinking])
        #expect(AssistantTurnPresentation.liveSummaryText(liveNT) == "Evaluating root cause")

        // Uncorroborated pendingClearedStep narration behind the trailing thought is still removable.
        narrationThenThought.replaceReconciledText("Unrelated reconciled text")
        #expect(narrationThenThought.liveRetainedSteps == [.init(kind: .thinking, text: "Evaluating root cause")])

        // (b) Thinking-only -> narration -> empty replace keeps the newer narration last.
        var thoughtThenNarration = StreamingReply(id: "r-tn")
        thoughtThenNarration.apply(delta("r-tn", seq: 1, text: "", blocks: [.thinking("Initial plan")]))
        thoughtThenNarration.apply(delta("r-tn", seq: 2, text: "Running check"))
        thoughtThenNarration.apply(delta("r-tn", seq: 3, text: "", replace: true))
        let liveTN = thoughtThenNarration.liveTurnState(activeOnly: true)
        #expect(liveTN.liveRetainedSteps.map(\.kind) == [.thinking, .narration])
        #expect(AssistantTurnPresentation.liveSummaryText(liveTN) == "Running check")
    }

    @Test @MainActor func liveRetainedStepsFifoBoundsOverflowAndTerminalNonLeak() throws {
        var countBounded = StreamingReply(id: "r-cnt")
        for idx in 1...20 {
            countBounded.apply(delta("r-cnt", seq: idx * 2 - 1, text: "", blocks: [.thinking("Thought \(idx)")]))
            countBounded.apply(delta("r-cnt", seq: idx * 2, text: "", replace: true))
        }
        #expect(countBounded.liveRetainedSteps.count == LiveRetainedStep.maxSteps)
        #expect(countBounded.clearedPreambles.isEmpty && countBounded.stepRevision == 0)
        #expect(!countBounded.preambleProjectionOverflowed)
        #expect(AssistantTurnPresentation.liveSummaryText(countBounded.liveTurnState(activeOnly: true)) == "Thought 20")

        var byteBounded = StreamingReply(id: "r-bytes")
        for idx in 1...12 {
            let body = "Entry \(idx) " + String(repeating: "x", count: 2_000)
            byteBounded.apply(delta("r-bytes", seq: idx * 2 - 1, text: "", blocks: [.thinking(body)]))
            byteBounded.apply(delta("r-bytes", seq: idx * 2, text: "", replace: true))
        }
        #expect(byteBounded.liveRetainedUTF8Bytes <= LiveRetainedStep.maxUTF8Bytes)
        #expect(byteBounded.liveRetainedSteps.last?.text.hasPrefix("Entry 12 ") == true)

        let plainFinal = ChatMessage(
            role: "assistant", id: "a-cnt", content: [.text("Final answer")], runId: "r-cnt", stopReason: "stop")
        countBounded.apply(TranscriptTestHost.makeFinalEvent("r-cnt", seq: 99, message: plainFinal))
        #expect(countBounded.liveTurnState(activeOnly: false).liveRetainedSteps.isEmpty)
        let built = ChatTimelineBuilder.build(messages: [], finishedReplies: [PendingReply(reply: countBounded)])
        guard case .assistantTurn(let finishedTurn) = built.first else { throw GatewayError.invalidResponse }
        #expect(finishedTurn.workSteps.isEmpty && finishedTurn.summaryLabel == nil)

        var overflowed = StreamingReply(id: "r-ovf")
        for idx in 1...17 {
            overflowed.apply(delta("r-ovf", seq: idx * 2 - 1, text: "Step \(idx)"))
            overflowed.apply(delta("r-ovf", seq: idx * 2, text: "", replace: true))
        }
        overflowed.apply(delta("r-ovf", seq: 35, text: "Trigger"))
        overflowed.apply(delta("r-ovf", seq: 36, text: "", replace: true))
        let overflowLive = overflowed.liveTurnState(activeOnly: true)
        #expect(overflowed.preambleProjectionOverflowed && overflowLive.liveRetainedSteps.isEmpty)
        #expect(AssistantTurnPresentation.liveSummaryText(overflowLive) == "Working…")
    }

    @Test @MainActor func disclosureMidFlightSeparationReversalAndReduceMotion() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let longThinking = (1...14).map { "Reasoning step line \($0) with detail." }.joined(separator: "\n")
        let chat = Chat(
            messages: [
                ChatMessage(role: "user", id: "u1", content: [.text("Prompt")], timestamp: 1_000),
                ChatMessage(
                    role: "assistant", id: "a1", content: [.thinking(longThinking), .text("Final visible prose.")],
                    runId: "r1", recordTimestampMs: 5_000, stopReason: "stop"),
                ChatMessage(role: "user", id: "u2", content: [.text("Next turn")])
            ],
            hasCompletedInitialLoad: true
        )
        host.apply(chat: chat, reduceMotion: false)
        try await host.awaitFullySettled()
        let turnID = controller.lastItemIDs[1]
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: turnID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let siblingPath = try #require(
            controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: controller.lastItemIDs[2])))
        let collapsedHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)

        controller.animateRowResize(rowID: cellID) { state.toggleCompletedExpanded(turnID: turnID) }
        let expandedHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        #expect(expandedHeight > collapsedHeight + 120)
        try await assertSiblingSeparationMidFlight(
            path: path, siblingPath: siblingPath, in: listView, low: collapsedHeight, high: expandedHeight)

        try await TranscriptTestHost.waitUntil { !controller.isAnimatingExplicitResize(rowID: cellID) }
        controller.animateRowResize(rowID: cellID) { state.toggleCompletedExpanded(turnID: turnID) }
        try await assertSiblingSeparationMidFlight(
            path: path, siblingPath: siblingPath, in: listView, low: collapsedHeight, high: expandedHeight)
        try await Task.sleep(for: .milliseconds(20))
        controller.animateRowResize(rowID: cellID) { state.toggleCompletedExpanded(turnID: turnID) }
        try await TranscriptTestHost.waitUntil { !controller.isAnimatingExplicitResize(rowID: cellID) }
        let reversedHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        #expect(state.isCompletedExpanded(turnID: turnID) && abs(reversedHeight - expandedHeight) <= 2.0)

        host.apply(chat: chat, reduceMotion: true)
        try await host.awaitFullySettled()
        controller.animateRowResize(rowID: cellID) { state.toggleCompletedExpanded(turnID: turnID) }
        #expect(!controller.isAnimatingExplicitResize(rowID: cellID))
        let settledCollapsed = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        #expect(abs(settledCollapsed - collapsedHeight) <= 2.0)
    }

    @Test @MainActor func liveDisclosureCollapsesWhenCanExpandDropsAndHeaderIsNotDisabled() async throws {
        let liveWait = LiveTurnState(
            runId: "r-wait", phase: "waiting_for_model", text: "", activityBlocks: [], endState: nil)
        let waitTurn = AssistantTurn(
            id: "run:r-wait", runId: "r-wait", workSteps: [], finalMessage: nil, liveState: liveWait, summaryLabel: nil)
        #expect(!AssistantTurnPresentation.canExpandLive(waitTurn, live: liveWait))
        let headerHost = UIHostingController(
            rootView: AssistantTurnView(turn: waitTurn, uiState: ChatTranscriptUIState()))
        let headerWin = TranscriptTestHost.attachToWindow(
            headerHost, frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        defer {
            headerWin?.isHidden = true
            headerWin?.rootViewController = nil
        }
        let allControlsEnabled = findSubviews(UIControl.self, in: headerHost.view).allSatisfy(\.isEnabled)
        #expect(allControlsEnabled)
        #expect(!findSubviews(UIActivityIndicatorView.self, in: headerHost.view).isEmpty)

        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let longThinking = (1...12).map { "Live reasoning \($0)." }.joined(separator: "\n")
        var liveRun = StreamingReply(id: "r-live")
        liveRun.apply(delta("r-live", seq: 1, text: "", blocks: [.thinking(longThinking)]))
        var liveChat = Chat(
            messages: [ChatMessage(role: "user", id: "u-live", content: [.text("Live")])],
            run: liveRun, hasCompletedInitialLoad: true
        )
        host.apply(scope: "c1::s-live", chat: liveChat, reduceMotion: true)
        try await host.awaitFullySettled()
        let liveID = try #require(controller.lastItemIDs.last)
        let liveCellID = ChatTranscriptViewController.CellID.row(scope: "c1::s-live", id: liveID)
        let livePath = try #require(controller.dataSource?.indexPath(for: liveCellID))
        let liveCollapsed = try #require(listView.layoutAttributesForItem(at: livePath)?.frame.height)

        let liveThinkingKey = ChatTranscriptUIState.scopedKey(rowID: liveID, child: "live-thinking-0")
        controller.animateRowResize(rowID: liveCellID) { state.toggleLiveExpanded(turnID: liveID) }
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return !state.markdownPresentation(for: liveThinkingKey).elements.isEmpty
        }
        try await host.awaitFullySettled()
        let liveExpanded = try #require(listView.layoutAttributesForItem(at: livePath)?.frame.height)
        #expect(liveExpanded > liveCollapsed + 100)

        liveChat.run?.activityBlocks = []
        liveChat.run?.liveRetainedSteps = []
        host.apply(scope: "c1::s-live", chat: liveChat, reduceMotion: true)
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return (listView.layoutAttributesForItem(at: livePath)?.frame.height ?? 999) <= liveCollapsed + 2.0
        }
    }

    @Test @MainActor func userBubbleCollapseRevealsOffTopAndClearsPrependAnchor() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))
        let tallPrompt = (1...32).map { "Tall collapsible prompt line \($0) with detail." }.joined(separator: "\n")
        let fourLine = (1...4).map { "Spacer line \($0) with enough text to occupy four full lines." }.joined(
            separator: "\n")
        let lead = (1...4).map { ChatMessage(role: "user", id: "lead-\($0)", content: [.text(fourLine)]) }
        let tail = (1...8).map { ChatMessage(role: "user", id: "tail-\($0)", content: [.text(fourLine)]) }
        let chat = Chat(
            messages: lead + [ChatMessage(role: "user", id: "u-tall", content: [.text(tallPrompt)])] + tail,
            hasCompletedInitialLoad: true
        )
        host.apply(chat: chat, reduceMotion: true)
        try await host.awaitFullySettled()
        let tallID = controller.lastItemIDs[lead.count]
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: tallID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let topInset = listView.adjustedContentInset.top

        controller.animateUserBubbleResize(rowID: cellID)
        listView.layoutIfNeeded()
        let expandedFrame = try #require(listView.layoutAttributesForItem(at: path)?.frame)
        host.drag(to: expandedFrame.minY + 120 - topInset)
        listView.layoutIfNeeded()
        controller.prependAnchor = ChatTranscriptViewController.PrependAnchor(
            rowID: tallID, relativeMinY: 0, interactionGeneration: controller.scrollState.userInteractionGeneration,
            snapshotGeneration: controller.snapshotGeneration)
        controller.animateUserBubbleResize(rowID: cellID)
        listView.layoutIfNeeded()
        let partialFrame = try #require(listView.layoutAttributesForItem(at: path)?.frame)
        let partialUnobscured = controller.unobscuredRect(in: listView)
        #expect(controller.prependAnchor == nil)
        #expect(abs(partialFrame.minY - (partialUnobscured.minY + 12)) <= 1.5)

        controller.animateUserBubbleResize(rowID: cellID)
        listView.layoutIfNeeded()
        let reExpanded = try #require(listView.layoutAttributesForItem(at: path)?.frame)
        host.drag(to: reExpanded.minY + 340 - topInset)
        listView.layoutIfNeeded()
        controller.animateUserBubbleResize(rowID: cellID)
        listView.layoutIfNeeded()
        let hiddenFrame = try #require(listView.layoutAttributesForItem(at: path)?.frame)
        let hiddenUnobscured = controller.unobscuredRect(in: listView)
        #expect(abs(hiddenFrame.minY - (hiddenUnobscured.minY + 12)) <= 1.5)
    }

    @Test @MainActor func userBubbleFillColorPreviewGuardsAndCollectionSelectionDisabled() async throws {
        let light = UserBubbleView.bubbleFillColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let dark = UserBubbleView.bubbleFillColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        var lightRed: CGFloat = 0
        var lightAlpha: CGFloat = 0
        var darkRed: CGFloat = 0
        var darkAlpha: CGFloat = 0
        #expect(light.getRed(&lightRed, green: nil, blue: nil, alpha: &lightAlpha) && lightAlpha == 1)
        #expect(dark.getRed(&darkRed, green: nil, blue: nil, alpha: &darkAlpha) && darkAlpha == 1)
        #expect(abs(lightRed - darkRed) > 0.5)

        let detached = UserBubbleView(frame: CGRect(x: 0, y: 0, width: 120, height: 40))
        detached.configure(text: "Hi", isExpanded: false, onToggle: nil, onSelectText: nil)
        let detachedInteraction = try #require(
            detached.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let detachedConfig = try #require(
            detached.contextMenuInteraction(detachedInteraction, configurationForMenuAtLocation: .zero))
        #expect(
            detached.contextMenuInteraction(
                detachedInteraction, configuration: detachedConfig,
                highlightPreviewForItemWithIdentifier: NSString(string: "d")) == nil)
        #expect(
            detached.contextMenuInteraction(
                detachedInteraction, configuration: detachedConfig,
                dismissalPreviewForItemWithIdentifier: NSString(string: "d")) == nil)

        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let listView = try #require(host.controller.collectionView)
        #expect(!listView.allowsSelection)
        host.apply(
            chat: Chat(
                messages: [ChatMessage(role: "user", id: "u1", content: [.text("Short")])],
                hasCompletedInitialLoad: true))
        try await host.awaitFullySettled()
        let path = try #require(
            host.controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: host.controller.lastItemIDs[0])))
        let cell = try #require(listView.cellForItem(at: path) as? TranscriptUserCell)
        let bubble = cell.bubbleView
        let interaction = try #require(bubble.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let config = try #require(bubble.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero))
        let preview = try #require(
            bubble.contextMenuInteraction(
                interaction, configuration: config, highlightPreviewForItemWithIdentifier: NSString(string: "h")))
        #expect(preview.parameters.visiblePath != nil && preview.parameters.shadowPath != nil)
        #expect(preview.parameters.shadowPath?.bounds == bubble.bounds)
    }

    @MainActor
    private func assertSiblingSeparationMidFlight(
        path: IndexPath, siblingPath: IndexPath, in listView: UICollectionView, low: CGFloat, high: CGFloat
    ) async throws {
        let cell = try #require(listView.cellForItem(at: path))
        let sibling = try #require(listView.cellForItem(at: siblingPath))
        var intermediateSamples = 0
        let deadline = ContinuousClock.now + .milliseconds(260)
        while ContinuousClock.now < deadline {
            CATransaction.flush()
            let listLayer = listView.layer.presentation() ?? listView.layer
            let cellLayer = cell.layer.presentation() ?? cell.layer
            let siblingLayer = sibling.layer.presentation() ?? sibling.layer
            let cellInList = cellLayer.convert(cellLayer.bounds, to: listLayer)
            let siblingInList = siblingLayer.convert(siblingLayer.bounds, to: listLayer)
            #expect(abs((siblingInList.minY - cellInList.maxY) - 18) <= 1.0)
            if cellLayer.bounds.height > low + 5 && cellLayer.bounds.height < high - 5 {
                intermediateSamples += 1
            }
            if intermediateSamples >= 2 { break }
            try await Task.sleep(for: .milliseconds(16))
        }
        #expect(intermediateSamples > 0)
    }
}

private func delta(
    _ id: String, seq: Int, text: String, replace: Bool? = nil, blocks: [ChatBlock]? = nil
) -> ChatEvent {
    ChatEvent(
        sessionKey: "s1", runId: id, seq: seq, state: .delta, phase: nil, deltaText: text, errorMessage: nil,
        stopReason: nil, replace: replace, message: blocks.map { ChatMessage(role: "assistant", content: $0) })
}

@MainActor
private func findSubviews<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
    var found: [T] = []
    if let match = root as? T { found.append(match) }
    for sub in root.subviews { found.append(contentsOf: findSubviews(type, in: sub)) }
    return found
}
