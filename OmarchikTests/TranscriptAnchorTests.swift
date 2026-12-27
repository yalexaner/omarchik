import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TranscriptAnchorTests {
    @MainActor
    private func awaitContentBeyondAnchor(
        _ controller: ChatTranscriptViewController, in listView: UICollectionView
    ) async throws {
        let anchorRowID = try #require(controller.spacerAnchor?.rowID)
        for _ in 0..<80 {
            listView.setNeedsLayout()
            listView.layoutIfNeeded()
            let anchorBottom = try #require(
                controller.measuredSendTarget(rowID: anchorRowID, in: listView)?.desiredBottomY
            )
            if controller.currentViewport(listView).realContentEndY >= anchorBottom { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        let anchorBottom = try #require(
            controller.measuredSendTarget(rowID: anchorRowID, in: listView)?.desiredBottomY
        )
        #expect(controller.currentViewport(listView).realContentEndY >= anchorBottom)
    }

    @Test @MainActor func coldOpenShortChatStaysTopAlignedAndLongChatJumpsToBottom() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        // Short chat opens top-aligned at -topInset with zero spacer and no return button.
        var shortChat = Chat()
        shortChat.hasCompletedInitialLoad = true
        shortChat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Ping")]),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Pong")], runId: "r1", stopReason: "stop")
        ]
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::short", state: state, chat: shortChat))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 0.5)
        #expect(!controller.scrollState.showReturnButton)

        // Long chat opens at targetOffsetForRealBottom with zero spacer and no return button.
        var longChat = Chat()
        longChat.hasCompletedInitialLoad = true
        longChat.messages = (0..<24).map {
            ChatMessage(role: "user", id: "lu\($0)", content: [.text("Long conversation line \($0)")])
        }
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::long", state: state, chat: longChat))
        try await TranscriptTestHost.awaitSettled(controller)
        let longViewport = controller.currentViewport(listView)
        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(longViewport.targetOffsetForRealBottom > longViewport.minimumOffsetY + 20)
        #expect(abs(listView.contentOffset.y - longViewport.targetOffsetForRealBottom) <= 1.5)
        #expect(!controller.scrollState.showReturnButton)

        // Reopening short chat resets cleanly to top-aligned with zero spacer.
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::short-reopen", state: state, chat: shortChat))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 0.5)
    }

    @Test @MainActor func turnOneUsesZeroSpacerAndTurnTwoPersistsSpacerAcrossShortReply() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)
        var consumed: [UUID] = []

        // Turn 1 send: zero spacer, stays at -topInset.
        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        let turn1 = LocalUserTurn(draftID: "d1", text: "First short", imagePreviews: [])
        chat.upsertLocalTurn(turn1)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn1), onConsume: { consumed.append($0) })
        try await host.awaitSettled { consumed.count >= 1 }

        #expect(consumed == [turn1.attemptID] && controller.scrollState.operation == .idle)
        #expect(controller.footerSpacerHeight == 0 && controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 1.0)

        // Turn 2 send: dedicated .spacer section inserted, Turn 2 anchored at top, pill hidden.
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
        #expect(
            controller.footerSpacerHeight > 0
                && controller.dataSource?.snapshot().sectionIdentifiers == [.main, .spacer]
        )
        #expect(controller.dataSource?.snapshot().itemIdentifiers(inSection: .spacer) == [.spacer(scope: "c1::s1")])
        let minY2 = try TranscriptTestHost.rowFrameMinY(rowID: turn2.presentationID, in: controller)
        let exp2 = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: minY2, topInset: listView.adjustedContentInset.top
        )
        #expect(abs(listView.contentOffset.y - exp2) <= 1.0 && !controller.scrollState.showReturnButton)

        // Short reply finishes: trailing spacer persists and pill stays hidden.
        let spacerBeforeReply = controller.footerSpacerHeight
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text("Second short")], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text("Another pong.")], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        host.apply(chat: chat)
        try await host.awaitSettled { consumed.count >= 2 }
        #expect(controller.footerSpacerHeight == spacerBeforeReply && !controller.scrollState.showReturnButton)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main, .spacer])
    }

    @Test @MainActor func prependPreservesAnchoredTurnAndJumpToBottomClearsSpacer() async throws {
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
        #expect(controller.footerSpacerHeight > 0)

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
        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
    }

    @Test @MainActor func streamingNeverStealsScrollAndSettledLongReplyClearsSpacerOnce() async throws {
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
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2), onConsume: { consumed.append($0) })
        try await host.awaitSettled { consumed.count >= 1 }
        #expect(controller.footerSpacerHeight > 0)
        let anchorOffset = listView.contentOffset.y

        // User scrolls up to Turn 1 during streaming; live growth never steals scroll or mutates spacer.
        let spacerAtSend = controller.footerSpacerHeight
        controller.scrollViewWillBeginDragging(listView)
        let scrolledUpOffset = -listView.adjustedContentInset.top
        listView.contentOffset.y = scrolledUpOffset
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)

        let longProse = (0..<40).map { "Streaming paragraph line \($0) with extra detail." }.joined(separator: "\n\n")
        var liveRun = StreamingReply(id: "d2")
        liveRun.text = longProse
        chat.run = liveRun
        host.apply(chat: chat)
        try await host.awaitSettled()
        try await awaitContentBeyondAnchor(controller, in: listView)

        #expect(controller.footerSpacerHeight == spacerAtSend && controller.scrollState.showReturnButton)
        #expect(abs(listView.contentOffset.y - scrolledUpOffset) <= 0.5)

        // Park back at Turn 2 anchor (unobscuredBottomY <= realContentEndY) and settle long reply:
        // spacer clears once with zero offset shift.
        listView.contentOffset.y = anchorOffset
        controller.scrollViewDidScroll(listView)
        chat.run = nil
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text("Turn two")], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text(longProse)], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        host.apply(chat: chat)
        try await host.awaitSettled()

        #expect(controller.footerSpacerHeight == 0 && controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - anchorOffset) <= 0.5)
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

        // Queue intent while snapshot is in flight, then nil intent (rollback) clears queue.
        controller.isApplyingSnapshot = true
        let intentA = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "da", userPresentationID: "local:da:user")
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: intentA))
        #expect(controller.queuedSendIntent?.intent.attemptID == intentA.attemptID)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: nil))
        #expect(controller.queuedSendIntent == nil)

        // Manual drag cancels queued intent and any active entrance animation.
        let intentB = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "db", userPresentationID: "local:db:user")
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: intentB))
        #expect(controller.queuedSendIntent?.intent.attemptID == intentB.attemptID)
        controller.scrollViewWillBeginDragging(listView)
        #expect(controller.queuedSendIntent == nil && controller.activeEntranceAnimator == nil)

        // Newest explicit action wins: newer jump clears older send.
        let intentC = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "dc", userPresentationID: "local:dc:user")
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: intentC))
        controller.requestJumpToBottom()
        #expect(controller.pendingJump?.scopeKey == "c1::s1" && controller.queuedSendIntent == nil)
        controller.pendingJump = nil
        controller.isApplyingSnapshot = false

        // Normal-motion send starts cell entrance animator and drag cancels it immediately.
        var consumed: [UUID] = []
        let turn = LocalUserTurn(draftID: "d-anim", text: "Animated send", imagePreviews: [])
        chat.upsertLocalTurn(turn)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn), reduceMotion: false,
                onConsume: { consumed.append($0) }
            )
        )
        try await TranscriptTestHost.awaitSettled(controller) { consumed.count >= 1 }
        #expect(controller.activeEntranceAnimator?.duration == 0.26)
        controller.scrollViewWillBeginDragging(listView)
        #expect(controller.activeEntranceAnimator == nil)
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

        // 1) Flick then Send: deceleration is active when Send arrives; Send must anchor.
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

        // 2) Send then drag: subsequent drag cancels queued intent and leaves user offset undisturbed.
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
