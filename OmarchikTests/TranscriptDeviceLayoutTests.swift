import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TranscriptDeviceLayoutTests {
    @MainActor
    private struct TallTurnFixture {
        var chat: Chat
        var liveRun: StreamingReply
        let assistantRowID: String
        let assistantPath: IndexPath
        let presentation: ChatMarkdownPresentation
    }

    @MainActor
    private func makeConfig(
        scope: String = "c1::s1", state: ChatTranscriptUIState, chat: Chat, reduceMotion: Bool = true
    ) -> ChatTranscriptCollectionView {
        ChatTranscriptCollectionView(
            scopeKey: scope, chat: chat, isConnected: true, hasMeasuredComposerInset: true, composerInset: 60,
            jumpToBottomNonce: 0, pendingLocalSendIntent: nil, reduceMotion: reduceMotion, uiState: state,
            loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {}, onRefresh: {},
            onConsumeLocalSendIntent: { _ in }, onReturnButtonVisibilityChange: { _ in }
        )
    }

    @MainActor
    private func makeController(state: ChatTranscriptUIState) -> (ChatTranscriptViewController, UIWindow?) {
        let controller = ChatTranscriptViewController(uiState: state)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            return (controller, window)
        }
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        controller.view.layoutIfNeeded()
        return (controller, nil)
    }

    @MainActor
    private func tearDown(_ controller: ChatTranscriptViewController, window: UIWindow?) {
        controller.teardown()
        window?.isHidden = true
        window?.rootViewController = nil
    }

    @MainActor
    private func awaitSettled(_ controller: ChatTranscriptViewController) async throws {
        try await waitUntil {
            !controller.isApplyingSnapshot && controller.scrollState.operation == .idle
                && controller.pendingConfig == nil && controller.sendDispatchTask == nil
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func minHostedSubviewY(in contentView: UIView) -> CGFloat {
        contentView.subviews.map { $0.convert($0.bounds, to: contentView).minY }.min() ?? 0
    }

    @MainActor
    private func mountTallStreamingTurn(
        state: ChatTranscriptUIState, controller: ChatTranscriptViewController
    ) async throws -> TallTurnFixture {
        let listView = try #require(controller.collectionView)
        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        let turn1Text = (0..<8).map { "Turn 1 paragraph \($0) with enough text." }.joined(separator: "\n\n")
        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Turn one prompt")]),
            ChatMessage(role: "assistant", id: "a1", content: [.text(turn1Text)], runId: "r1", stopReason: "stop"),
            ChatMessage(role: "user", id: "u2", content: [.text("Turn two prompt")])
        ]
        var liveRun = StreamingReply(id: "r2")
        liveRun.text = (0..<24).map { "Turn 2 streaming paragraph \($0) with extra detail." }.joined(separator: "\n\n")
        chat.run = liveRun

        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller)
        let turn1RowID = try #require(controller.lastItemIDs.dropFirst().first)
        let turn1Markdown = state.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: turn1RowID, child: "prose-0")
        )
        let rowID = try #require(controller.lastItemIDs.last)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: rowID)))
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: rowID, child: "prose-0"))
        try await waitUntil {
            turn1Markdown.displayedSource == ChatMarkdownSource(text: turn1Text) && turn1Markdown.displayedIsSettled
                && markdown.displayedSource == ChatMarkdownSource(text: liveRun.text)
        }
        try await waitUntil {
            listView.layoutIfNeeded()
            return (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > 800
                && controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
        }
        return TallTurnFixture(
            chat: chat, liveRun: liveRun, assistantRowID: rowID, assistantPath: path, presentation: markdown
        )
    }

    @Test @MainActor func streamingCellIsClippedTopAlignedAndLeavesPriorUserRowInvariant() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = [ChatMessage(role: "user", id: "u1", content: [.text("First prompt")])]
        var liveRun = StreamingReply(id: "r1")
        liveRun.text = "Initial streaming sentence."
        chat.run = liveRun
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller)
        let buildsBeforePatch = state.structuralBuildCount

        let userID = try #require(controller.lastItemIDs.first)
        let userPath = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: userID)))
        let assistantID = try #require(controller.lastItemIDs.last)
        let assistantPath = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: assistantID)))
        let markdown = state.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: assistantID, child: "prose-0")
        )
        try await waitUntil { markdown.displayedSource == ChatMarkdownSource(text: liveRun.text) }
        listView.layoutIfNeeded()

        let userCell = try #require(listView.cellForItem(at: userPath))
        let assistantCell = try #require(listView.cellForItem(at: assistantPath))
        #expect(userCell.clipsToBounds && userCell.contentView.clipsToBounds)
        #expect(assistantCell.clipsToBounds && assistantCell.contentView.clipsToBounds)

        let userFrameBefore = try #require(listView.layoutAttributesForItem(at: userPath)?.frame)
        let heightBefore = try #require(listView.layoutAttributesForItem(at: assistantPath)?.frame.height)
        #expect(minHostedSubviewY(in: assistantCell.contentView) >= -0.5)

        liveRun.text += "\n\n" + (1...8).map { "Streaming paragraph \($0) with extra prose." }.joined(separator: "\n\n")
        chat.run = liveRun
        controller.apply(makeConfig(state: state, chat: chat))
        #expect(state.structuralBuildCount == buildsBeforePatch)
        try await waitUntil { markdown.displayedSource == ChatMarkdownSource(text: liveRun.text) }
        try await waitUntil {
            (listView.layoutAttributesForItem(at: assistantPath)?.frame.height ?? 0) > heightBefore + 100
        }

        let userFrameAfter = try #require(listView.layoutAttributesForItem(at: userPath)?.frame)
        let assistantFrameAfter = try #require(listView.layoutAttributesForItem(at: assistantPath)?.frame)
        #expect(userFrameAfter == userFrameBefore && assistantFrameAfter.minY >= userFrameAfter.maxY)
        #expect(assistantCell.clipsToBounds && assistantCell.contentView.clipsToBounds)
        #expect(minHostedSubviewY(in: assistantCell.contentView) >= -0.5)
    }

    @Test @MainActor func coalescedPassiveFlushRetriesAfterSnapshotAndSkipsExplicitResize() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = [ChatMessage(role: "user", id: "u1", content: [.text("Prompt")])]
        var liveRun = StreamingReply(id: "r1")
        liveRun.text = "Short start."
        chat.run = liveRun
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller)

        let assistantID = try #require(controller.lastItemIDs.last)
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: assistantID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let markdown = state.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: assistantID, child: "prose-0")
        )
        try await waitUntil { markdown.displayedSource == ChatMarkdownSource(text: liveRun.text) }
        listView.layoutIfNeeded()

        let heightBefore = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        let cell = try #require(listView.cellForItem(at: path))

        controller.passiveFlush.explicitResizeCounts[cellID] = 1
        controller.enqueuePassiveRowFlush(rowID: cellID, measuredHeight: heightBefore + 200)
        #expect(!controller.passiveFlush.pendingRows.contains(cellID))
        #expect(controller.passiveFlush.deferredDuringExplicitResize[cellID] == heightBefore + 200)
        controller.passiveFlush.explicitResizeCounts.removeAll()
        controller.passiveFlush.deferredDuringExplicitResize.removeAll()

        controller.isApplyingSnapshot = true
        liveRun.text += "\n\n" + (1...8).map { "Queued paragraph \($0) during snapshot." }.joined(separator: "\n\n")
        chat.run = liveRun
        _ = state.syncTimeline(scopeKey: "c1::s1", chat: chat, isConnected: true)
        try await waitUntil { markdown.displayedSource == ChatMarkdownSource(text: liveRun.text) }
        try await waitUntil { controller.passiveFlush.pendingRows.contains(cellID) }
        #expect(controller.passiveFlush.flushTask == nil)
        #expect(cell.clipsToBounds && cell.contentView.clipsToBounds && minHostedSubviewY(in: cell.contentView) >= -0.5)

        controller.isApplyingSnapshot = false
        try await waitUntil {
            controller.passiveFlush.pendingRows.isEmpty
                && (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > heightBefore + 100
        }
    }

    @Test @MainActor func straddlingAssistantGrowthKeepsOffsetStationaryAndPreservesGuardExceptions() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)
        let layout = try #require(listView.collectionViewLayout as? TranscriptCompositionalLayout)
        var fixture = try await mountTallStreamingTurn(state: state, controller: controller)

        let initialFrame = try #require(listView.layoutAttributesForItem(at: fixture.assistantPath)?.frame)
        let topInset = listView.adjustedContentInset.top
        listView.setContentOffset(CGPoint(x: 0, y: initialFrame.minY + 180 - topInset), animated: false)
        listView.layoutIfNeeded()
        let unobscuredTop = listView.contentOffset.y + topInset
        #expect(initialFrame.minY < unobscuredTop && initialFrame.maxY > unobscuredTop)

        let offsetBefore = listView.contentOffset.y
        fixture.liveRun.text +=
            "\n\n" + (24..<36).map { "Appended streaming paragraph \($0) growing cell." }.joined(separator: "\n\n")
        fixture.chat.run = fixture.liveRun
        controller.apply(makeConfig(state: state, chat: fixture.chat))
        try await waitUntil { fixture.presentation.displayedSource == ChatMarkdownSource(text: fixture.liveRun.text) }
        try await waitUntil {
            controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
                && (listView.layoutAttributesForItem(at: fixture.assistantPath)?.frame.height ?? 0)
                    > initialFrame.height + 100
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(abs(listView.contentOffset.y - offsetBefore) <= 0.5)

        let synthetic = UICollectionViewLayoutInvalidationContext()
        synthetic.invalidateItems(at: [fixture.assistantPath])
        synthetic.contentOffsetAdjustment = CGPoint(x: 12, y: 120)
        layout.invalidateLayout(with: synthetic)
        #expect(synthetic.contentOffsetAdjustment == CGPoint(x: 12, y: 0))

        controller.prependAnchor = ChatTranscriptViewController.PrependAnchor(
            rowID: fixture.assistantRowID, relativeMinY: 0,
            interactionGeneration: controller.scrollState.userInteractionGeneration,
            snapshotGeneration: controller.snapshotGeneration
        )
        let prependCtx = UICollectionViewLayoutInvalidationContext()
        prependCtx.invalidateItems(at: [fixture.assistantPath])
        prependCtx.contentOffsetAdjustment = CGPoint(x: 0, y: 90)
        layout.invalidateLayout(with: prependCtx)
        #expect(prependCtx.contentOffsetAdjustment.y == 90)
        controller.prependAnchor = nil
    }

    @Test @MainActor func rowWhollyAboveViewportPreservesOffsetCompensation() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)
        _ = try await mountTallStreamingTurn(state: state, controller: controller)

        let turn1RowID = try #require(controller.lastItemIDs.dropFirst().first)
        let turn1Path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: turn1RowID)))
        let turn1Frame = try #require(listView.layoutAttributesForItem(at: turn1Path)?.frame)
        listView.setContentOffset(
            CGPoint(x: 0, y: turn1Frame.maxY + 80 - listView.adjustedContentInset.top), animated: false
        )
        listView.layoutIfNeeded()
        #expect(turn1Frame.maxY <= listView.contentOffset.y + listView.adjustedContentInset.top)

        let offsetBeforeAbove = listView.contentOffset.y
        if let box = state.box(for: turn1RowID), case .assistantTurn(let turn) = box.item {
            let expanded = ChatMessage(
                role: "assistant", id: "a1",
                content: [.text((0..<18).map { "Turn 1 grown paragraph \($0)." }.joined(separator: "\n\n"))],
                runId: "r1", stopReason: "stop"
            )
            box.item = .assistantTurn(
                AssistantTurn(
                    id: turn.id, runId: turn.runId, workSteps: turn.workSteps, finalMessage: expanded,
                    liveState: nil, summaryLabel: turn.summaryLabel, notices: turn.notices,
                    finalRemoteImageMessageIDs: turn.finalRemoteImageMessageIDs
                )
            )
        }
        try await waitUntil {
            listView.layoutIfNeeded()
            return listView.contentOffset.y > offsetBeforeAbove + 100
        }
        #expect(listView.contentOffset.y > offsetBeforeAbove + 100)
    }

    @Test @MainActor func streamedGrowthDuringExplicitDisclosureResizeFlushesAfterAnimation() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        var chat = Chat(hasCompletedInitialLoad: true)
        chat.messages = [ChatMessage(role: "user", id: "u1", content: [.text("Prompt")])]
        var run = StreamingReply(id: "r1")
        let thinkMsg = ChatMessage(role: "assistant", content: [.thinking("Working")], runId: "r1")
        run.apply(
            ChatEvent(
                sessionKey: "s", runId: "r1", seq: 1, state: .delta, phase: nil, deltaText: "Initial line.",
                errorMessage: nil, stopReason: nil, replace: nil, message: thinkMsg
            )
        )
        chat.run = run
        controller.apply(makeConfig(state: state, chat: chat, reduceMotion: false))
        try await awaitSettled(controller)

        let turnID = try #require(controller.lastItemIDs.last)
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: turnID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await waitUntil { markdown.displayedSource?.text == "Initial line." }
        listView.layoutIfNeeded()
        controller.animateRowResize(rowID: cellID) { state.toggleLiveExpanded(turnID: turnID) }
        #expect(controller.isAnimatingExplicitResize(rowID: cellID))
        let heightAfterExpand = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)

        run.text += "\n\n" + (1...12).map { "Deferred growth paragraph \($0)." }.joined(separator: "\n\n")
        chat.run = run
        controller.apply(makeConfig(state: state, chat: chat, reduceMotion: false))
        try await waitUntil { markdown.displayedSource?.text == run.text }
        try await waitUntil {
            !controller.isAnimatingExplicitResize(rowID: cellID) && controller.passiveFlush.pendingRows.isEmpty
                && (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > heightAfterExpand + 120
        }
        #expect(controller.passiveFlush.deferredDuringExplicitResize.isEmpty)
    }

    @Test @MainActor func sameIDUserReplacementKeepsExpansionAndTallerButtonClearance() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        let fourLines = (1...4).map { "Line \($0) fits." }.joined(separator: "\n")
        let sixLines = (1...6).map { "Line \($0) of optimistic user prompt." }.joined(separator: "\n")
        let sixNormalized = (1...6).map { "Line \($0) of echoed user prompt." }.joined(separator: "\n")
        let sevenLines = (1...7).map { "Line \($0) of longer echoed user prompt." }.joined(separator: "\n")
        var chat = Chat(hasCompletedInitialLoad: true)
        chat.messages = [ChatMessage(role: "user", id: "u-four", content: [.text(fourLines)])]
        chat.upsertLocalTurn(LocalUserTurn(draftID: "d-same", text: sixLines, imagePreviews: []))
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller)

        let fourPath = try #require(
            controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: controller.lastItemIDs[0])))
        let rowID = try #require(controller.lastItemIDs.last)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: rowID)))
        try await waitUntil {
            listView.layoutIfNeeded()
            let fourH = listView.layoutAttributesForItem(at: fourPath)?.frame.height ?? 0
            let sixH = listView.layoutAttributesForItem(at: path)?.frame.height ?? 0
            return fourH > 70 && sixH > fourH + 8
        }
        let fourHeight = try #require(listView.layoutAttributesForItem(at: fourPath)?.frame.height)
        let collapsedWithChevron = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)

        // Equal-line normalized echo AND 6->7 line echo under same rowID must keep chevron (height > 4-line height).
        for echoed in [sixNormalized, sevenLines] {
            chat.messages = [
                ChatMessage(role: "user", id: "u-four", content: [.text(fourLines)]),
                ChatMessage(role: "user", id: "u-echo", content: [.text(echoed)], idempotencyKey: "d-same:user")
            ]
            chat.localTurns = []
            controller.apply(makeConfig(state: state, chat: chat))
            try await awaitSettled(controller)
            try await Task.sleep(for: .milliseconds(30))
            listView.layoutIfNeeded()
            let echoedHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
            #expect(controller.lastItemIDs.last == rowID && echoedHeight > fourHeight + 8)
            #expect(abs(echoedHeight - collapsedWithChevron) <= 1.5)
        }

        // Dynamic Type taller return button (64 pt) increases reveal clearance from 68 pt to 88 pt.
        let view = TranscriptViewport(offsetY: 100, boundsHeight: 600, bottomInset: 60, contentHeight: 1_200)
        #expect(
            TranscriptBubbleRevealGeometry.targetOffsetY(
                bubbleMinY: 400, bubbleMaxY: 600, viewport: view, isReturnButtonVisible: true, returnButtonHeight: 64
            ) == 148)
    }
}
