import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TranscriptAnchorTests {
    @MainActor
    private func awaitContentBeyondAnchor(
        rowID: String, _ controller: ChatTranscriptViewController, in listView: UICollectionView
    ) async throws {
        for _ in 0..<80 {
            listView.setNeedsLayout()
            listView.layoutIfNeeded()
            let anchorBottom = try #require(
                controller.measuredSendTarget(rowID: rowID, in: listView)?.desiredBottomY
            )
            if controller.currentViewport(listView).realContentHeight >= anchorBottom { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        let anchorBottom = try #require(
            controller.measuredSendTarget(rowID: rowID, in: listView)?.desiredBottomY
        )
        #expect(controller.currentViewport(listView).realContentHeight >= anchorBottom)
    }

    @Test @MainActor func coldOpenShortChatStaysTopAlignedAndLongChatJumpsToBottom() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var shortChat = Chat()
        shortChat.hasCompletedInitialLoad = true
        shortChat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Ping")]),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Pong")], runId: "r1", stopReason: "stop")
        ]
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::short", state: state, chat: shortChat))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 0.5)
        #expect(!controller.scrollState.showReturnButton)

        var longChat = Chat()
        longChat.hasCompletedInitialLoad = true
        longChat.messages = (0..<24).map {
            ChatMessage(role: "user", id: "lu\($0)", content: [.text("Long conversation line \($0)")])
        }
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::long", state: state, chat: longChat))
        try await TranscriptTestHost.awaitSettled(controller)
        let longViewport = controller.currentViewport(listView)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(longViewport.targetOffsetForRealBottom > longViewport.minimumOffsetY + 20)
        #expect(abs(listView.contentOffset.y - longViewport.targetOffsetForRealBottom) <= 1.5)
        #expect(!controller.scrollState.showReturnButton)

        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::short-reopen", state: state, chat: shortChat))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 0.5)
    }

    @Test @MainActor func turnOneUsesZeroReserveAndTurnTwoReconcilesReserveAcrossShortReply() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)
        var consumed: [UUID] = []

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        let turn1 = LocalUserTurn(draftID: "d1", text: "First short", imagePreviews: [])
        chat.upsertLocalTurn(turn1)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn1), onConsume: { consumed.append($0) })
        try await host.awaitSettled { consumed.count >= 1 }

        #expect(consumed == [turn1.attemptID] && controller.scrollState.operation == .idle)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 1.0)

        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("First short")], idempotencyKey: "d1:user"),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Short reply")], runId: "d1", stopReason: "stop")
        ]
        chat.localTurns = []
        let turn2 = LocalUserTurn(draftID: "d2", text: "Second short", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2), onConsume: { consumed.append($0) })
        try await host.awaitSettled { consumed.count >= 2 }

        #expect(consumed == [turn1.attemptID, turn2.attemptID] && controller.scrollState.operation == .idle)
        #expect(controller.bottomReserveInset > 0 && listView.contentInset.bottom == controller.bottomReserveInset)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        let minY2 = try TranscriptTestHost.rowFrameMinY(rowID: turn2.presentationID, in: controller)
        let exp2 = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: minY2, topInset: listView.adjustedContentInset.top
        )
        #expect(abs(listView.contentOffset.y - exp2) <= 1.0 && !controller.scrollState.showReturnButton)

        // Short reply finishes: reserve shrinks by reply height to exact deficit while Turn 2 stays pinned at 12 pt.
        let reserveBeforeReply = controller.bottomReserveInset
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text("Second short")], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text("Another pong.")], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        let expected = try #require(controller.measuredSendTarget(rowID: turn2.presentationID, in: listView))
        #expect(controller.bottomReserveInset > 0 && controller.bottomReserveInset < reserveBeforeReply)
        #expect(abs(controller.bottomReserveInset - expected.neededReserve) <= 1.0)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
        #expect(!controller.scrollState.showReturnButton)
    }

    @Test @MainActor func prependPreservesAnchoredTurnAndJumpToBottomClearsReserve() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        var consumed: [UUID] = []

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("First short")]),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Short reply")], runId: "d1", stopReason: "stop")
        ]
        let turn2 = LocalUserTurn(draftID: "d2", text: "Second short", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2),
                onConsume: { consumed.append($0) }
            ))
        try await TranscriptTestHost.awaitSettled(controller) { consumed.count >= 1 }
        #expect(controller.bottomReserveInset > 0)

        let relBefore =
            try TranscriptTestHost.rowFrameMinY(rowID: turn2.presentationID, in: controller) - listView.contentOffset.y
        chat.messages.insert(
            ChatMessage(role: "user", id: "older-0", content: [.text("Older history row inserted above")]), at: 0
        )
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller) { consumed.count >= 1 }
        listView.setNeedsLayout()
        listView.layoutIfNeeded()
        let relAfter =
            try TranscriptTestHost.rowFrameMinY(rowID: turn2.presentationID, in: controller) - listView.contentOffset.y
        #expect(abs(relAfter - relBefore) <= 1.5)

        controller.requestJumpToBottom()
        try await TranscriptTestHost.awaitSettled(controller) { consumed.count >= 1 }
        #expect(
            controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0 && controller.sendAnchor == nil)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
    }

    @Test @MainActor func streamingNeverStealsScrollAndLongGrowthClearsReserveImmediately() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)
        var consumed: [UUID] = []

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Turn one")]),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Reply one")], runId: "r1", stopReason: "stop")
        ]
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        // Start active chat.run BEFORE manual drag so Regime 2 applies while streaming.
        var liveRun = StreamingReply(id: "d2")
        liveRun.text = "Starting..."
        chat.run = liveRun
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2), onConsume: { consumed.append($0) })
        try await host.awaitFullySettled()
        #expect(consumed == [turn2.attemptID] && controller.bottomReserveInset > 0)
        let anchorOffset = listView.contentOffset.y

        // User scrolls up to Turn 1 during active run; reserve retires immediately without stealing scroll.
        controller.scrollViewWillBeginDragging(listView)
        let scrolledUpOffset = -listView.adjustedContentInset.top
        listView.contentOffset.y = scrolledUpOffset
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(
            controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0 && controller.sendAnchor == nil)

        let longProse = (0..<40).map { "Streaming paragraph line \($0) with extra detail." }.joined(separator: "\n\n")
        liveRun.text = longProse
        chat.run = liveRun
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        try await awaitContentBeyondAnchor(rowID: turn2.presentationID, controller, in: listView)
        try await host.awaitFullySettled()

        // 40-paragraph growth immediately clears bottomReserveInset to 0 without stealing scroll.
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        #expect(controller.scrollState.showReturnButton)
        #expect(abs(listView.contentOffset.y - scrolledUpOffset) <= 0.5)

        // Park back at Turn 2 anchor and settle long reply: zero reserve, retired anchor, zero offset shift.
        listView.contentOffset.y = anchorOffset
        controller.scrollViewDidScroll(listView)
        chat.run = nil
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text("Turn two")], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text(longProse)], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        host.apply(chat: chat)
        try await host.awaitFullySettled()

        #expect(controller.bottomReserveInset == 0 && controller.sendAnchor == nil)
        #expect(abs(listView.contentOffset.y - anchorOffset) <= 0.5)
    }

    @Test(arguments: [false, true])
    @MainActor func shortTurnTwoCompletionRatchetsAndRetiresOnManualScrollAcrossContentLengths(
        longPriorContent: Bool
    ) async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: longPriorContent ? 28 : 6)
        host.apply(chat: chat)
        try await host.awaitFullySettled()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two short completion", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()

        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(
                role: "assistant", id: "a2", content: [.text("Brief final reply.")], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        listView.layoutIfNeeded()

        let settled = controller.currentViewport(listView)
        let measured = try #require(controller.measuredSendTarget(rowID: turn2.presentationID, in: listView))
        let visibleHeight = settled.boundsHeight - settled.composerOcclusion
        if longPriorContent {
            #expect(
                settled.realContentHeight > visibleHeight
                    && settled.targetOffsetForRealBottom > settled.minimumOffsetY + 20)
        } else {
            #expect(
                settled.realContentHeight < visibleHeight
                    && abs(settled.targetOffsetForRealBottom - settled.minimumOffsetY) <= 0.5)
        }
        #expect(measured.neededReserve > 80 && abs(controller.bottomReserveInset - measured.neededReserve) <= 1.0)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
        assertRatchetAndFlickRetirement(
            controller: controller, listView: listView, settled: settled, measured: measured)
    }

    @MainActor
    private func assertRatchetAndFlickRetirement(
        controller: ChatTranscriptViewController, listView: UICollectionView,
        settled: TranscriptViewport, measured: TranscriptSendTarget
    ) {
        let dragTo: (CGFloat, Bool) -> Void = { offsetY, decelerate in
            controller.scrollViewWillBeginDragging(listView)
            listView.setContentOffset(CGPoint(x: 0, y: offsetY), animated: false)
            controller.scrollViewDidScroll(listView)
            controller.scrollViewDidEndDragging(listView, willDecelerate: decelerate)
            if decelerate { controller.scrollViewDidEndDecelerating(listView) }
        }
        let initialReserve = controller.bottomReserveInset
        let midY = settled.targetOffsetForRealBottom + (measured.targetOffset - settled.targetOffsetForRealBottom) / 2
        #expect(midY > settled.targetOffsetForRealBottom + 10)
        dragTo(midY, false)
        let expectedRatchet = max(
            0, midY + settled.boundsHeight - settled.composerOcclusion - settled.realContentHeight)
        #expect(controller.bottomReserveInset > 0 && controller.bottomReserveInset < initialReserve)
        #expect(
            abs(controller.bottomReserveInset - expectedRatchet) <= 1.0 && abs(listView.contentOffset.y - midY) <= 1.0)
        dragTo(settled.targetOffsetForRealBottom, false)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0 && controller.sendAnchor == nil)
        for _ in 0..<2 {
            let afterRetire = controller.currentViewport(listView)
            #expect(abs(afterRetire.maximumOffsetY - afterRetire.targetOffsetForRealBottom) <= 0.5)
            dragTo(afterRetire.maximumOffsetY, true)
            #expect(controller.bottomReserveInset == 0 && controller.sendAnchor == nil)
            #expect(listView.contentOffset.y <= afterRetire.targetOffsetForRealBottom + 0.5)
        }
    }

    @Test @MainActor func rollbackAndDragCancelQueuedSendAndClearEntrance() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = Chat(
            messages: (0..<6).map { ChatMessage(role: "user", id: "m\($0)", content: [.text("Message \($0)")]) })
        chat.hasCompletedInitialLoad = true
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)

        controller.isApplyingSnapshot = true
        let intentA = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "da", userPresentationID: "local:da:user")
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: intentA))
        #expect(controller.queuedSendIntent?.intent.attemptID == intentA.attemptID)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: nil))
        #expect(controller.queuedSendIntent == nil)
        let intentB = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "db", userPresentationID: "local:db:user")
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: intentB))
        #expect(controller.queuedSendIntent?.intent.attemptID == intentB.attemptID)
        controller.scrollViewWillBeginDragging(listView)
        #expect(controller.queuedSendIntent == nil && controller.activeEntranceAnimator == nil)
        let intentC = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "dc", userPresentationID: "local:dc:user")
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: intentC))
        controller.requestJumpToBottom()
        #expect(controller.pendingJump?.scopeKey == "c1::s1" && controller.queuedSendIntent == nil)
        controller.pendingJump = nil
        controller.isApplyingSnapshot = false

        var consumed: [UUID] = []
        var observedDuration: TimeInterval?
        var cancelled = false
        let turn = LocalUserTurn(draftID: "d-anim", text: "Animated send", imagePreviews: [])
        chat.upsertLocalTurn(turn)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn), reduceMotion: false,
                onConsume: {
                    guard $0 == turn.attemptID else { return }
                    consumed.append($0)
                    observedDuration = controller.activeEntranceAnimator?.duration
                    let active = controller.scrollState.operation != .idle
                    controller.scrollViewWillBeginDragging(listView)
                    cancelled =
                        active && controller.activeEntranceAnimator == nil && controller.scrollState.operation == .idle
                }))
        try await TranscriptTestHost.waitUntil { consumed.contains(turn.attemptID) }
        #expect(observedDuration == 0.26 && cancelled)
    }

    @Test @MainActor func flickThenSendAnchorsWhileSendThenDragCancels() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = (0..<12).map {
            ChatMessage(role: "user", id: "m\($0)", content: [.text("Older message \($0)")])
        }
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)

        controller.scrollViewWillBeginDragging(listView)
        listView.contentOffset.y = 0
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        #expect(!controller.scrollState.isUserDragging && controller.scrollState.isDecelerating)

        var consumed: [UUID] = []
        let flickTurn = LocalUserTurn(draftID: "d-flick", text: "After flick", imagePreviews: [])
        chat.upsertLocalTurn(flickTurn)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(flickTurn), onConsume: { consumed.append($0) })
        try await host.awaitSettled { consumed.count >= 1 }
        #expect(consumed == [flickTurn.attemptID])
        let expY = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: try TranscriptTestHost.rowFrameMinY(rowID: flickTurn.presentationID, in: controller),
            topInset: listView.adjustedContentInset.top
        )
        #expect(abs(listView.contentOffset.y - expY) <= 1.0)

        controller.isApplyingSnapshot = true
        let dragTurn = LocalUserTurn(draftID: "d-drag", text: "Cancelled by drag", imagePreviews: [])
        chat.upsertLocalTurn(dragTurn)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(dragTurn), onConsume: { consumed.append($0) })
        controller.scrollViewWillBeginDragging(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        controller.isApplyingSnapshot = false
        controller.onSnapshotApplied()
        #expect(controller.queuedSendIntent == nil && controller.scrollState.operation == .idle)
    }
}
