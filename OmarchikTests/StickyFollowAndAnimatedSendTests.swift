import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct StickyFollowAndAnimatedSendTests {
    @MainActor
    private func makeLongChat(count: Int = 18) -> Chat {
        var chat = Chat(hasCompletedInitialLoad: true)
        chat.messages = (0..<count).map {
            ChatMessage(role: "user", id: "u-\($0)", content: [.text("Message line \($0) filling viewport.")])
        }
        return chat
    }

    @MainActor
    private func waitForProse(
        _ text: String, rowID: String, in host: TranscriptTestHost
    ) async throws {
        let listView = try #require(host.controller.collectionView)
        let markdown = host.state.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: rowID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return markdown.displayedSource?.text == text && !markdown.elements.isEmpty
                && host.controller.passiveFlush.pendingRows.isEmpty
                && host.controller.passiveFlush.flushTask == nil
        }
    }

    @Test @MainActor func stickyFollowTracksStreamingCancelsOnUpwardDragAndReArmsOnPillTap() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))

        var chat = makeLongChat()
        var run = StreamingReply(id: "r-live")
        run.text = "Initial streamed paragraph."
        chat.run = run
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        let liveRowID = try #require(controller.lastItemIDs.last)
        try await waitForProse(run.text, rowID: liveRowID, in: host)
        #expect(controller.scrollState.isFollowingBottom && !controller.scrollState.showReturnButton)

        // Streaming growth tracks real bottom automatically with zero pill flash.
        run.text += "\n\n" + (1...12).map { "Streamed follow paragraph \($0) with detail." }.joined(separator: "\n\n")
        chat.run = run
        host.apply(chat: chat)
        try await waitForProse(run.text, rowID: liveRowID, in: host)
        try await host.awaitFullySettled()
        let followed = controller.currentViewport(listView)
        #expect(controller.scrollState.isFollowingBottom && !controller.scrollState.showReturnButton)
        #expect(abs(listView.contentOffset.y - followed.targetOffsetForRealBottom) <= 1.5)

        // Upward drag immediately cancels sticky follow; further streaming does not steal scroll.
        let readingOffset = max(followed.minimumOffsetY, followed.targetOffsetForRealBottom - 180)
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: 0, y: readingOffset), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(!controller.scrollState.isFollowingBottom && controller.scrollState.showReturnButton)

        run.text += "\n\n" + (13...22).map { "Post-cancel paragraph \($0) should not steal." }.joined(separator: "\n\n")
        chat.run = run
        host.apply(chat: chat)
        try await waitForProse(run.text, rowID: liveRowID, in: host)
        try await host.awaitFullySettled()
        #expect(!controller.scrollState.isFollowingBottom && abs(listView.contentOffset.y - readingOffset) <= 1.0)

        // Tapping Scroll to bottom re-arms sticky follow and tracks subsequent streaming.
        controller.requestJumpToBottom()
        try await host.awaitFullySettled()
        #expect(controller.scrollState.isFollowingBottom && !controller.scrollState.showReturnButton)
        run.text += "\n\n" + (23...30).map { "Re-armed follow paragraph \($0)." }.joined(separator: "\n\n")
        chat.run = run
        host.apply(chat: chat)
        try await waitForProse(run.text, rowID: liveRowID, in: host)
        try await host.awaitFullySettled()
        let afterReArm = controller.currentViewport(listView)
        #expect(controller.scrollState.isFollowingBottom && !controller.scrollState.showReturnButton)
        #expect(abs(listView.contentOffset.y - afterReArm.targetOffsetForRealBottom) <= 1.5)
    }

    @Test @MainActor func manualDownwardScrollArmsOnlyAtRealBottomWithoutLiveReserve() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))

        var chat = makeLongChat(count: 14)
        let turn = LocalUserTurn(draftID: "d-res", text: "Turn with reserve", imagePreviews: [])
        chat.upsertLocalTurn(turn)
        chat.run = StreamingReply(id: "d-res")
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn))
        try await host.awaitFullySettled()
        #expect(!controller.scrollState.isFollowingBottom && controller.bottomReserveInset > 100)

        // Inside live reserve (above and past targetOffsetForRealBottom): downward motion must NOT arm follow.
        let withReserve = controller.currentViewport(listView)
        var state = TranscriptScrollState()
        state.beginManualScroll()
        let belowInsideReserve = TranscriptViewport(
            offsetY: withReserve.targetOffsetForRealBottom + 40, boundsHeight: withReserve.boundsHeight,
            topInset: withReserve.topInset, composerOcclusion: withReserve.composerOcclusion,
            contentHeight: withReserve.contentHeight, bottomReserveInset: withReserve.bottomReserveInset
        )
        for prevY in [withReserve.targetOffsetForRealBottom - 40, withReserve.targetOffsetForRealBottom + 20] {
            state.observeScroll(
                previousOffsetY: prevY, viewport: belowInsideReserve, hasSendAnchor: true, isUserScroll: true
            )
            #expect(!state.isFollowingBottom)
        }

        // Clear reserve via Scroll to bottom then scroll up to test 19 pt vs <= 2 pt downward arming.
        controller.requestJumpToBottom()
        try await host.awaitFullySettled()
        let settled = controller.currentViewport(listView)
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: 0, y: settled.targetOffsetForRealBottom - 160), animated: false)
        controller.scrollViewDidScroll(listView)
        #expect(!controller.scrollState.isFollowingBottom && controller.scrollState.showReturnButton)

        // Stopping 19 pt short hides pill (<= 20) without arming follow.
        listView.setContentOffset(CGPoint(x: 0, y: settled.targetOffsetForRealBottom - 19), animated: false)
        controller.scrollViewDidScroll(listView)
        #expect(!controller.scrollState.showReturnButton && !controller.scrollState.isFollowingBottom)

        // Reaching within 2 pt of real bottom with zero reserve and no anchor arms follow.
        listView.setContentOffset(CGPoint(x: 0, y: settled.targetOffsetForRealBottom - 1), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(controller.scrollState.isFollowingBottom)

        // Bottom rubber-band bounce-back (offsetY > target -> target) must preserve follow.
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: 0, y: settled.targetOffsetForRealBottom + 36), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        listView.setContentOffset(CGPoint(x: 0, y: settled.targetOffsetForRealBottom), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDecelerating(listView)
        #expect(controller.scrollState.isFollowingBottom)
    }

    @Test @MainActor func shortReplyAndComposerGrowthAtRealBottomStayVisibleWithoutPillFlash() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))

        var chat = makeLongChat(count: 14)
        var run = StreamingReply(id: "r-short")
        run.phase = "working"
        chat.run = run
        host.apply(chat: chat, composerInset: 60)
        try await host.awaitFullySettled()
        let liveRowID = try #require(controller.lastItemIDs.last)
        #expect(controller.scrollState.isFollowingBottom && !controller.scrollState.showReturnButton)

        // 3-line short reply arrives (~65 pt > 48 pt showThreshold): viewport tracks bottom with zero pill flash.
        let threeLines = "Line one of short reply.\n\nLine two right below it.\n\nLine three stays unobscured."
        run.text = threeLines
        chat.run = run
        host.apply(chat: chat, composerInset: 60)
        try await waitForProse(threeLines, rowID: liveRowID, in: host)
        try await host.awaitFullySettled()

        let lastPath = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: liveRowID)))
        let lastFrame = try #require(listView.layoutAttributesForItem(at: lastPath)?.frame)
        #expect(lastFrame.maxY <= controller.unobscuredRect(in: listView).maxY + 1.5)
        #expect(!controller.scrollState.showReturnButton && controller.returnButton.isHidden)

        // Growing composer inset (60 -> 140) while following keeps the last row above the taller composer.
        host.apply(chat: chat, composerInset: 140)
        try await host.awaitFullySettled()
        let afterComposerGrow = controller.currentViewport(listView)
        #expect(abs(listView.contentOffset.y - afterComposerGrow.targetOffsetForRealBottom) <= 1.5)
        #expect(lastFrame.maxY <= controller.unobscuredRect(in: listView).maxY + 1.5)
        #expect(!controller.scrollState.showReturnButton)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func animatedTurnTwoSendPreReservesRestingHeightCompletesAndStaysParked() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 12)
        host.apply(chat: chat, reduceMotion: false)
        try await host.awaitFullySettled()
        host.openKeyboard()
        #expect(controller.scrollState.isFollowingBottom)

        var consumed: [UUID] = []
        let turn2 = LocalUserTurn(draftID: "d-anim", text: "Animated Turn 2 send", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(
            chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2), reduceMotion: false,
            onConsume: { consumed.append($0) }
        )
        try await TranscriptTestHost.waitUntil { consumed == [turn2.attemptID] }
        #expect(!controller.scrollState.isFollowingBottom)
        #expect(controller.activeCorrectionPasses == 0 && controller.bottomReserveInset > 100)

        // Hide keyboard during animated send; watchdog/delegate settles Turn 2 pinned at 12 pt.
        host.postWillChange(from: 306, to: 0)
        host.setHeight(700)
        host.postDidChange(to: 0)
        try await host.awaitFullySettled()
        #expect(controller.scrollState.operation == .idle && !controller.scrollState.isFollowingBottom)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.5)

        // Long streamed reply must keep Turn 2 parked at top instead of auto-following.
        let parkedOffset = listView.contentOffset.y
        var run = StreamingReply(id: "d-anim")
        run.text = (1...24).map { "Parked streaming paragraph \($0) must not steal scroll." }.joined(separator: "\n\n")
        chat.run = run
        host.apply(chat: chat, reduceMotion: false)
        let liveRowID = try #require(controller.lastItemIDs.last)
        try await waitForProse(run.text, rowID: liveRowID, in: host)
        try await host.awaitFullySettled()
        #expect(!controller.scrollState.isFollowingBottom && abs(listView.contentOffset.y - parkedOffset) <= 1.5)
    }

    @Test @MainActor func liveUpwardDragRatchetsActiveRunReserveMidDragAndBlocksVoidReentry() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 34)
        host.apply(chat: chat)
        try await host.awaitFullySettled()

        let turn2 = LocalUserTurn(draftID: "d-ratchet", text: "Turn 2 active run", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        var run = StreamingReply(id: "d-ratchet")
        run.phase = "working"
        chat.run = run
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()

        let initialReserve = controller.bottomReserveInset
        let startViewport = controller.currentViewport(listView)
        #expect(startViewport.targetOffsetForRealBottom > startViewport.minimumOffsetY + 60)
        #expect(initialReserve > 150 && startViewport.offsetY > startViewport.targetOffsetForRealBottom + 80)

        // Partial upward drag WITHOUT lifting finger ratchets reserve live with 0.0 pt offset shift.
        controller.scrollViewWillBeginDragging(listView)
        let midY =
            startViewport.targetOffsetForRealBottom
            + (startViewport.offsetY - startViewport.targetOffsetForRealBottom) / 2
        listView.setContentOffset(CGPoint(x: 0, y: midY), animated: false)
        controller.scrollViewDidScroll(listView)

        let expectedMidReserve = max(
            0, midY + startViewport.boundsHeight - startViewport.composerOcclusion - startViewport.realContentHeight
        )
        #expect(controller.bottomReserveInset < initialReserve - 20)
        #expect(abs(controller.bottomReserveInset - expectedMidReserve) <= 1.0)
        #expect(abs(listView.contentOffset.y - midY) <= 0.5)
        let midViewport = controller.currentViewport(listView)
        #expect(abs(midViewport.maximumOffsetY - midY) <= 1.0)

        // Reversing direction downward mid-drag cannot re-inflate reserve or arm follow.
        listView.setContentOffset(CGPoint(x: 0, y: midY + 40), animated: false)
        controller.scrollViewDidScroll(listView)
        #expect(abs(controller.bottomReserveInset - expectedMidReserve) <= 1.0)
        #expect(!controller.scrollState.isFollowingBottom && controller.sendAnchor != nil)

        // Continuing upward to real bottom retires reserve and anchor live during drag.
        listView.setContentOffset(CGPoint(x: 0, y: startViewport.targetOffsetForRealBottom), animated: false)
        controller.scrollViewDidScroll(listView)
        #expect(
            controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0 && controller.sendAnchor == nil)
        #expect(abs(listView.contentOffset.y - startViewport.targetOffsetForRealBottom) <= 0.5)

        // Dragging slightly up then back down to real bottom now arms sticky follow cleanly.
        listView.setContentOffset(CGPoint(x: 0, y: startViewport.targetOffsetForRealBottom - 40), animated: false)
        controller.scrollViewDidScroll(listView)
        listView.setContentOffset(CGPoint(x: 0, y: startViewport.targetOffsetForRealBottom), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(controller.scrollState.isFollowingBottom)
    }

    @Test @MainActor func headerPrefixChangeProgrammaticWriteAndNonUpwardDragPreserveFollow() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))

        var chat = makeLongChat(count: 18)
        var run = StreamingReply(id: "r-follow")
        run.text = "Initial live line."
        chat.run = run
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        let liveRowID = try #require(controller.lastItemIDs.last)
        try await waitForProse(run.text, rowID: liveRowID, in: host)
        #expect(controller.scrollState.isFollowingBottom)

        // Header appearance (olderPage) + prepended prefix above visible rows preserves follow without prependAnchor.
        chat.olderPage = .older("cursor-1")
        chat.messages.insert(ChatMessage(role: "user", id: "older-0", content: [.text("Older history row")]), at: 0)
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        let afterPrepend = controller.currentViewport(listView)
        #expect(controller.scrollState.isFollowingBottom && controller.prependAnchor == nil)
        #expect(abs(listView.contentOffset.y - afterPrepend.targetOffsetForRealBottom) <= 1.5)
        #expect(!controller.scrollState.showReturnButton)

        // Direct idle non-user upward offset callback (no drag/deceleration) preserves follow and updates offset.
        let shiftedUp = max(afterPrepend.minimumOffsetY, afterPrepend.targetOffsetForRealBottom - 120)
        listView.setContentOffset(CGPoint(x: 0, y: shiftedUp), animated: false)
        controller.scrollViewDidScroll(listView)
        #expect(controller.scrollState.isFollowingBottom)
        #expect(abs((controller.lastObservedOffsetY ?? -999) - shiftedUp) <= 0.5)
        controller.followBottomIfNeeded(in: listView)
        #expect(abs(listView.contentOffset.y - afterPrepend.targetOffsetForRealBottom) <= 1.5)

        // Explicit status-bar scroll-to-top delegate disarms follow.
        controller.scrollViewDidScrollToTop(listView)
        #expect(!controller.scrollState.isFollowingBottom)
        controller.requestJumpToBottom()
        try await host.awaitFullySettled()
        #expect(controller.scrollState.isFollowingBottom)

        // Non-upward drag + bottom bounce while streaming grows content settles back to real bottom on release.
        let beforeDragBottom = controller.currentViewport(listView).targetOffsetForRealBottom
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: 0, y: beforeDragBottom + 24), animated: false)
        controller.scrollViewDidScroll(listView)
        run.text += "\n\n" + (1...10).map { "Growth during non-upward drag line \($0)." }.joined(separator: "\n\n")
        chat.run = run
        host.apply(chat: chat)
        try await waitForProse(run.text, rowID: liveRowID, in: host)
        #expect(controller.scrollState.isFollowingBottom)

        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        let settled = controller.currentViewport(listView)
        #expect(controller.scrollState.isFollowingBottom && !controller.scrollState.showReturnButton)
        #expect(abs(listView.contentOffset.y - settled.targetOffsetForRealBottom) <= 1.5)
    }

    @Test @MainActor func activeUpwardDragDuringKeyboardTransitionRatchetsReserveAndDisarmsFollow() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))

        // 1) Interactive keyboard hide during active upward drag ratchets reserve using resting bounds override.
        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 18)
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        host.openKeyboard()
        let turn2 = LocalUserTurn(draftID: "d-kb-drag", text: "Turn 2 kb drag", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()

        host.postWillChange(from: 306, to: 0)
        #expect(controller.keyboardState.isTransitioning && controller.bottomReserveInset > 150)
        let startReserve = controller.bottomReserveInset
        let startOffset = listView.contentOffset.y

        controller.scrollViewWillBeginDragging(listView)
        let draggedUp = startOffset - 100
        listView.setContentOffset(CGPoint(x: 0, y: draggedUp), animated: false)
        controller.scrollViewDidScroll(listView)
        #expect(controller.bottomReserveInset < startReserve - 80 && controller.bottomReserveInset > 0)
        #expect(abs(listView.contentOffset.y - draggedUp) <= 0.5 && controller.sendAnchor != nil)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        host.setHeight(700)
        host.postDidChange(to: 0)

        // 2) Active upward drag while keyboard is transitioning also disarms sticky bottom-follow immediately.
        controller.requestJumpToBottom()
        try await host.awaitFullySettled()
        host.openKeyboard()
        #expect(controller.scrollState.isFollowingBottom)
        host.postWillChange(from: 306, to: 0)
        #expect(controller.keyboardState.isTransitioning)
        let followOffset = listView.contentOffset.y
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: 0, y: followOffset - 120), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(!controller.scrollState.isFollowingBottom)
    }
}
