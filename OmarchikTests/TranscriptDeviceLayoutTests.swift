import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TranscriptDeviceLayoutTests {
    @MainActor
    private struct LiveRowFixture {
        var chat: Chat
        var liveRun: StreamingReply
        let rowID: String
        let cellID: ChatTranscriptViewController.CellID
        let path: IndexPath
        let cell: TranscriptRowCell
        let markdown: ChatMarkdownPresentation
        let baseline: (model: CGFloat, presented: CGFloat)
    }

    @MainActor
    private func activityIndicator(in view: UIView) -> UIActivityIndicatorView? {
        (view as? UIActivityIndicatorView) ?? view.subviews.lazy.compactMap { activityIndicator(in: $0) }.first
    }

    @MainActor
    private func headerMinY(in cell: TranscriptRowCell) throws -> (model: CGFloat, presented: CGFloat) {
        let indicator = try #require(activityIndicator(in: cell.contentView))
        let presentedLayer = indicator.layer.presentation() ?? indicator.layer
        let containerLayer = cell.contentView.layer.presentation() ?? cell.contentView.layer
        return (
            indicator.convert(indicator.bounds, to: cell.contentView).minY,
            presentedLayer.convert(presentedLayer.bounds, to: containerLayer).minY
        )
    }

    @MainActor
    private func assertTopPinned(_ cell: TranscriptRowCell, baseline: (model: CGFloat, presented: CGFloat)) throws {
        let hostView = try #require(cell.hostingController?.view)
        let current = try headerMinY(in: cell)
        #expect(abs(hostView.frame.minY) <= 0.5 && abs(current.model - baseline.model) <= 0.5)
        #expect(abs(current.presented - baseline.presented) <= 0.5)
    }

    @MainActor
    private func assertSettledUnanimated(
        _ cell: TranscriptRowCell, baseline: (model: CGFloat, presented: CGFloat)
    ) throws {
        let hostView = try #require(cell.hostingController?.view)
        let presentedHeight = cell.layer.presentation()?.bounds.height ?? cell.bounds.height
        #expect(hostView.frame.maxY <= cell.contentView.bounds.height + 0.5)
        #expect(abs(presentedHeight - cell.bounds.height) <= 0.5 && (cell.layer.animationKeys() ?? []).isEmpty)
        try assertTopPinned(cell, baseline: baseline)
    }

    @MainActor
    private func verifyHeldStreamResize(
        _ fixture: LiveRowFixture, host: TranscriptTestHost, expectGrowing: Bool, preFlushAction: () -> Void = {}
    ) async throws -> CGFloat {
        let listView = try #require(host.controller.collectionView)
        let hostView = try #require(fixture.cell.hostingController?.view)
        let heightBefore = fixture.cell.bounds.height
        host.controller.isApplyingSnapshot = true
        _ = host.state.syncTimeline(scopeKey: "c1::s1", chat: fixture.chat, isConnected: true)
        try await TranscriptTestHost.waitUntil {
            fixture.markdown.displayedSource == ChatMarkdownSource(text: fixture.liveRun.text)
                && host.controller.passiveFlush.pendingRows.contains(fixture.cellID)
        }
        preFlushAction()
        CATransaction.flush()
        #expect(abs(fixture.cell.bounds.height - heightBefore) < 0.5)
        #expect(expectGrowing ? hostView.frame.height > heightBefore + 100 : hostView.frame.height < heightBefore - 100)
        try assertTopPinned(fixture.cell, baseline: fixture.baseline)

        host.controller.isApplyingSnapshot = false
        try await TranscriptTestHost.waitUntil {
            let height = listView.layoutAttributesForItem(at: fixture.path)?.frame.height ?? heightBefore
            let moved = expectGrowing ? height > heightBefore + 100 : height < heightBefore - 100
            return host.controller.passiveFlush.pendingRows.isEmpty
                && host.controller.passiveFlush.flushTask == nil && moved
        }
        CATransaction.flush()
        try assertSettledUnanimated(fixture.cell, baseline: fixture.baseline)
        return try #require(listView.layoutAttributesForItem(at: fixture.path)?.frame.height)
    }

    @MainActor
    private func mountStreamingRow(
        host: TranscriptTestHost, initialText: String? = nil, includePriorTallTurn: Bool = false
    ) async throws -> LiveRowFixture {
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        var chat = Chat(hasCompletedInitialLoad: true)
        let turn1Text = (0..<8).map { "Turn 1 paragraph \($0) with enough text." }.joined(separator: "\n\n")
        chat.messages =
            includePriorTallTurn
            ? [
                ChatMessage(role: "user", id: "u1", content: [.text("Turn one prompt")]),
                ChatMessage(role: "assistant", id: "a1", content: [.text(turn1Text)], runId: "r1", stopReason: "stop"),
                ChatMessage(role: "user", id: "u2", content: [.text("Turn two prompt")])
            ] : [ChatMessage(role: "user", id: "u1", content: [.text("First prompt")])]
        var liveRun = StreamingReply(id: includePriorTallTurn ? "r2" : "r1")
        liveRun.text =
            initialText
            ?? (0..<24).map { "Turn 2 streaming paragraph \($0) with extra detail." }.joined(separator: "\n\n")
        chat.run = liveRun
        host.apply(chat: chat)
        try await host.awaitSettled()

        let rowID = try #require(controller.lastItemIDs.last)
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: rowID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: rowID, child: "prose-0"))
        let turn1Markdown: ChatMarkdownPresentation? =
            includePriorTallTurn
            ? state.markdownPresentation(
                for: ChatTranscriptUIState.scopedKey(
                    rowID: try #require(controller.lastItemIDs.dropFirst().first), child: "prose-0")) : nil
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            let turn1Ready =
                turn1Markdown.map {
                    $0.displayedSource == ChatMarkdownSource(text: turn1Text) && $0.displayedIsSettled
                } ?? true
            let tallReady =
                !includePriorTallTurn || (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > 800
            return turn1Ready && tallReady && markdown.displayedSource == ChatMarkdownSource(text: liveRun.text)
                && controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
        }
        let cell = try #require(listView.cellForItem(at: path) as? TranscriptRowCell)
        return LiveRowFixture(
            chat: chat, liveRun: liveRun, rowID: rowID, cellID: cellID, path: path, cell: cell,
            markdown: markdown, baseline: try headerMinY(in: cell)
        )
    }

    @Test @MainActor func streamingCellIsClippedTopAlignedAndLeavesPriorUserRowInvariant() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        var tornDown = false
        defer { if !tornDown { host.tearDown() } }
        let listView = try #require(host.controller.collectionView)
        var fixture = try await mountStreamingRow(host: host, initialText: "Initial streaming sentence.")
        let buildsBeforePatch = host.state.structuralBuildCount
        let userID = try #require(host.controller.lastItemIDs.first)
        let userPath = try #require(host.controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: userID)))
        let userCell = try #require(listView.cellForItem(at: userPath) as? TranscriptUserCell)
        #expect(userCell.clipsToBounds && userCell.contentView.clipsToBounds)
        #expect(fixture.cell.clipsToBounds && fixture.cell.contentView.clipsToBounds)
        #expect(host.controller.children.contains { $0 === fixture.cell.hostingController })
        let userFrameBefore = try #require(listView.layoutAttributesForItem(at: userPath)?.frame)
        let heightBefore = try #require(listView.layoutAttributesForItem(at: fixture.path)?.frame.height)
        let fittingBefore = try #require(fixture.cell.hostingController).sizeThatFits(
            in: CGSize(width: fixture.cell.bounds.width, height: .greatestFiniteMagnitude)
        ).height
        #expect(heightBefore > 30 && heightBefore < 120 && abs(heightBefore - ceil(fittingBefore)) <= 1.0)

        fixture.liveRun.text +=
            "\n\n" + (1...8).map { "Streaming paragraph \($0) with extra prose." }.joined(separator: "\n\n")
        fixture.chat.run = fixture.liveRun
        _ = try await verifyHeldStreamResize(fixture, host: host, expectGrowing: true)
        #expect(host.state.structuralBuildCount == buildsBeforePatch)
        let userFrameAfter = try #require(listView.layoutAttributesForItem(at: userPath)?.frame)
        let assistantFrameAfter = try #require(listView.layoutAttributesForItem(at: fixture.path)?.frame)
        #expect(userFrameAfter == userFrameBefore && assistantFrameAfter.minY >= userFrameAfter.maxY)

        fixture.liveRun.text = "Initial streaming sentence."
        fixture.liveRun.replaceRevision += 1
        fixture.chat.run = fixture.liveRun
        let shrunkHeight = try await verifyHeldStreamResize(fixture, host: host, expectGrowing: false)
        #expect(abs(shrunkHeight - heightBefore) <= 2.0)

        host.tearDown()
        tornDown = true
        #expect(host.controller.children.isEmpty && fixture.cell.hostingController == nil)
    }

    @Test @MainActor func coalescedPassiveFlushRetriesAfterSnapshotAndSkipsExplicitResize() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let listView = try #require(host.controller.collectionView)
        var fixture = try await mountStreamingRow(host: host, initialText: "Short start.")
        let heightBefore = try #require(listView.layoutAttributesForItem(at: fixture.path)?.frame.height)

        host.controller.passiveFlush.explicitResizeCounts[fixture.cellID] = 1
        host.controller.enqueuePassiveRowFlush(rowID: fixture.cellID, measuredHeight: heightBefore + 200)
        #expect(!host.controller.passiveFlush.pendingRows.contains(fixture.cellID))
        #expect(host.controller.passiveFlush.deferredDuringExplicitResize[fixture.cellID] == heightBefore + 200)
        host.controller.passiveFlush.explicitResizeCounts.removeAll()
        host.controller.passiveFlush.deferredDuringExplicitResize.removeAll()

        fixture.liveRun.text +=
            "\n\n" + (1...8).map { "Queued paragraph \($0) during snapshot." }.joined(separator: "\n\n")
        fixture.chat.run = fixture.liveRun
        _ = try await verifyHeldStreamResize(fixture, host: host, expectGrowing: true) {
            #expect(
                host.controller.passiveFlush.flushTask == nil
                    && fixture.cell.clipsToBounds && fixture.cell.contentView.clipsToBounds
            )
        }
    }

    @Test @MainActor func straddlingAssistantGrowthKeepsOffsetStationaryAndPreservesGuardExceptions() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))
        let layout = try #require(listView.collectionViewLayout as? TranscriptCompositionalLayout)
        var fixture = try await mountStreamingRow(host: host, includePriorTallTurn: true)

        let initialFrame = try #require(listView.layoutAttributesForItem(at: fixture.path)?.frame)
        let topInset = listView.adjustedContentInset.top
        listView.setContentOffset(CGPoint(x: 0, y: initialFrame.minY + 180 - topInset), animated: false)
        listView.layoutIfNeeded()
        let unobscuredTop = listView.contentOffset.y + topInset
        #expect(initialFrame.minY < unobscuredTop && initialFrame.maxY > unobscuredTop)

        let offsetBefore = listView.contentOffset.y
        fixture.liveRun.text +=
            "\n\n" + (24..<36).map { "Appended streaming paragraph \($0) growing cell." }.joined(separator: "\n\n")
        fixture.chat.run = fixture.liveRun
        host.apply(chat: fixture.chat)
        try await TranscriptTestHost.waitUntil {
            fixture.markdown.displayedSource == ChatMarkdownSource(text: fixture.liveRun.text)
                && controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
                && (listView.layoutAttributesForItem(at: fixture.path)?.frame.height ?? 0) > initialFrame.height + 100
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(abs(listView.contentOffset.y - offsetBefore) <= 0.5)

        let synthetic = UICollectionViewLayoutInvalidationContext()
        synthetic.invalidateItems(at: [fixture.path])
        synthetic.contentOffsetAdjustment = CGPoint(x: 12, y: 120)
        layout.invalidateLayout(with: synthetic)
        #expect(synthetic.contentOffsetAdjustment == CGPoint(x: 12, y: 0))

        controller.prependAnchor = ChatTranscriptViewController.PrependAnchor(
            rowID: fixture.rowID, relativeMinY: 0,
            interactionGeneration: controller.scrollState.userInteractionGeneration,
            snapshotGeneration: controller.snapshotGeneration
        )
        let prependCtx = UICollectionViewLayoutInvalidationContext()
        prependCtx.invalidateItems(at: [fixture.path])
        prependCtx.contentOffsetAdjustment = CGPoint(x: 0, y: 90)
        layout.invalidateLayout(with: prependCtx)
        #expect(prependCtx.contentOffsetAdjustment.y == 90)
        controller.prependAnchor = nil
    }

    @Test @MainActor func streamingGrowthDuringActiveManualScrollKeepsTopPinnedAndNonAnimated() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let listView = try #require(host.controller.collectionView)
        var fixture = try await mountStreamingRow(host: host, includePriorTallTurn: true)
        let initialFrame = try #require(listView.layoutAttributesForItem(at: fixture.path)?.frame)
        let startY = initialFrame.minY + 180 - listView.adjustedContentInset.top
        listView.setContentOffset(CGPoint(x: 0, y: startY), animated: false)
        listView.layoutIfNeeded()
        host.controller.scrollViewWillBeginDragging(listView)
        let (displacedY, furtherY) = (startY + 42, startY + 70)
        listView.setContentOffset(CGPoint(x: 0, y: displacedY), animated: false)
        listView.layoutIfNeeded()
        fixture.liveRun.text +=
            "\n\n" + (24..<36).map { "Manual scroll paragraph \($0) growing cell." }.joined(separator: "\n\n")
        fixture.chat.run = fixture.liveRun
        _ = try await verifyHeldStreamResize(fixture, host: host, expectGrowing: true) {
            listView.setContentOffset(CGPoint(x: 0, y: furtherY), animated: false)
        }
        #expect(abs(listView.contentOffset.y - furtherY) <= 0.5)
        host.controller.scrollViewDidEndDragging(listView, willDecelerate: false)
    }

    @Test @MainActor func rowWhollyAboveViewportPreservesOffsetCompensation() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        _ = try await mountStreamingRow(host: host, includePriorTallTurn: true)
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
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return listView.contentOffset.y > offsetBeforeAbove + 100
        }
        #expect(listView.contentOffset.y > offsetBeforeAbove + 100)
    }

    @Test @MainActor func streamedGrowthDuringExplicitDisclosureResizeFlushesAfterAnimation() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = Chat(
            messages: [ChatMessage(role: "user", id: "u1", content: [.text("Prompt")])], hasCompletedInitialLoad: true
        )
        var run = StreamingReply(id: "r1")
        let thinkMsg = ChatMessage(role: "assistant", content: [.thinking("Working")], runId: "r1")
        run.apply(
            ChatEvent(
                sessionKey: "s", runId: "r1", seq: 1, state: .delta, phase: nil, deltaText: "Initial line.",
                errorMessage: nil, stopReason: nil, replace: nil, message: thinkMsg
            )
        )
        chat.run = run
        host.apply(chat: chat, reduceMotion: false)
        try await host.awaitSettled()

        let turnID = try #require(controller.lastItemIDs.last)
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: turnID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil { markdown.displayedSource?.text == "Initial line." }
        listView.layoutIfNeeded()
        controller.animateRowResize(rowID: cellID) { state.toggleLiveExpanded(turnID: turnID) }
        #expect(controller.isAnimatingExplicitResize(rowID: cellID))
        let heightAfterExpand = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)

        run.text += "\n\n" + (1...12).map { "Deferred growth paragraph \($0)." }.joined(separator: "\n\n")
        chat.run = run
        host.apply(chat: chat, reduceMotion: false)
        try await TranscriptTestHost.waitUntil {
            markdown.displayedSource?.text == run.text && !controller.isAnimatingExplicitResize(rowID: cellID)
                && controller.passiveFlush.pendingRows.isEmpty
                && (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > heightAfterExpand + 120
        }
        #expect(controller.passiveFlush.deferredDuringExplicitResize.isEmpty)
    }

    @Test @MainActor func sameIDUserReplacementKeepsExpansionAndTallerButtonClearance() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))
        let fourLines = (1...4).map { "Line \($0) fits." }.joined(separator: "\n")
        let sixLines = (1...6).map { "Line \($0) of optimistic user prompt." }.joined(separator: "\n")
        var chat = Chat(
            messages: [ChatMessage(role: "user", id: "u-four", content: [.text(fourLines)])],
            hasCompletedInitialLoad: true
        )
        chat.upsertLocalTurn(LocalUserTurn(draftID: "d-same", text: sixLines, imagePreviews: []))
        host.apply(chat: chat)
        try await host.awaitSettled()

        let fourPath = try #require(
            controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: controller.lastItemIDs[0])))
        let rowID = try #require(controller.lastItemIDs.last)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: rowID)))
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            let fourH = listView.layoutAttributesForItem(at: fourPath)?.frame.height ?? 0
            return fourH > 70 && (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > fourH + 8
        }
        let fourHeight = try #require(listView.layoutAttributesForItem(at: fourPath)?.frame.height)
        let collapsedWithChevron = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        for echoed in [
            (1...6).map { "Line \($0) of echoed user prompt." }.joined(separator: "\n"),
            (1...7).map { "Line \($0) of longer echoed user prompt." }.joined(separator: "\n")
        ] {
            chat.messages = [
                ChatMessage(role: "user", id: "u-four", content: [.text(fourLines)]),
                ChatMessage(role: "user", id: "u-echo", content: [.text(echoed)], idempotencyKey: "d-same:user")
            ]
            chat.localTurns = []
            host.apply(chat: chat)
            try await host.awaitSettled()
            try await Task.sleep(for: .milliseconds(30))
            listView.layoutIfNeeded()
            let echoedHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
            #expect(controller.lastItemIDs.last == rowID && echoedHeight > fourHeight + 8)
            #expect(abs(echoedHeight - collapsedWithChevron) <= 1.5)
        }
        let view = TranscriptViewport(offsetY: 100, boundsHeight: 600, composerOcclusion: 60, contentHeight: 1_200)
        #expect(
            TranscriptBubbleRevealGeometry.targetOffsetY(
                bubbleMinY: 400, bubbleMaxY: 600, viewport: view, isReturnButtonVisible: true, returnButtonHeight: 64
            ) == 148)
    }
}
