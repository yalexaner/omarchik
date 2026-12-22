import Foundation
import Testing
import UIKit

@testable import Omarchik

struct TranscriptAnchorTests {
    @MainActor
    private func makeConfig(
        state: ChatTranscriptUIState, chat: Chat, intent: LocalSendIntent? = nil,
        reduceMotion: Bool = true, onConsume: @escaping (UUID) -> Void = { _ in }
    ) -> ChatTranscriptCollectionView {
        ChatTranscriptCollectionView(
            scopeKey: "c1::s1", chat: chat, isConnected: true,
            hasMeasuredComposerInset: true, composerInset: 60,
            jumpToBottomNonce: 0, pendingLocalSendIntent: intent, reduceMotion: reduceMotion, uiState: state,
            loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {},
            onRefresh: {}, onConsumeLocalSendIntent: onConsume,
            onReturnButtonVisibilityChange: { _ in }
        )
    }

    @MainActor
    private func awaitSettled(
        _ controller: ChatTranscriptViewController, count: () -> Int, target: Int
    ) async throws {
        for _ in 0..<60 {
            if !controller.isApplyingSnapshot, controller.scrollState.operation == .idle, count() >= target {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let state = "applying=\(controller.isApplyingSnapshot), op=\(controller.scrollState.operation)"
        Issue.record("Timed out awaiting settled transcript (\(state), count=\(count())/\(target))")
        throw GatewayError.timedOut
    }

    @MainActor
    private func rowFrameMinY(rowID: String, in controller: ChatTranscriptViewController) throws -> CGFloat {
        let listView = try #require(controller.collectionView)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: rowID)))
        return try #require(listView.layoutAttributesForItem(at: path)).frame.minY
    }

    private func makeIntent(_ turn: LocalUserTurn) -> LocalSendIntent {
        LocalSendIntent(
            sessionKey: "s1", attemptID: turn.attemptID, draftID: turn.draftID,
            userPresentationID: turn.presentationID
        )
    }

    @Test @MainActor func twoShortSendsAlignMeasuredRowsAndHoldSpacer() async throws {
        let state = ChatTranscriptUIState()
        let controller = ChatTranscriptViewController(uiState: state)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        controller.view.layoutIfNeeded()
        let listView = try #require(controller.collectionView)
        var consumed: [UUID] = []

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        let turn1 = LocalUserTurn(draftID: "d1", text: "First short", imagePreviews: [])
        chat.upsertLocalTurn(turn1)
        controller.apply(makeConfig(state: state, chat: chat, intent: makeIntent(turn1)) { consumed.append($0) })
        try await awaitSettled(controller, count: { consumed.count }, target: 1)

        #expect(consumed == [turn1.attemptID] && controller.scrollState.operation == .idle)
        #expect(controller.footerSpacerHeight > 0)
        let exp1 = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: try rowFrameMinY(rowID: turn1.presentationID, in: controller),
            topInset: listView.adjustedContentInset.top
        )
        #expect(abs(listView.contentOffset.y - exp1) <= 1.0)

        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("First short")], idempotencyKey: "d1:user"),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Short reply")], runId: "d1", stopReason: "stop")
        ]
        chat.localTurns = []
        let turn2 = LocalUserTurn(draftID: "d2", text: "Second short", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(makeConfig(state: state, chat: chat, intent: makeIntent(turn2)) { consumed.append($0) })
        try await awaitSettled(controller, count: { consumed.count }, target: 2)

        #expect(consumed == [turn1.attemptID, turn2.attemptID] && controller.scrollState.operation == .idle)
        let minY2 = try rowFrameMinY(rowID: turn2.presentationID, in: controller)
        let exp2 = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: minY2, topInset: listView.adjustedContentInset.top
        )
        #expect(abs(listView.contentOffset.y - exp2) <= 1.0)

        let relBefore = minY2 - listView.contentOffset.y
        chat.messages.insert(
            ChatMessage(role: "user", id: "older-0", content: [.text("Older history row inserted above")]), at: 0
        )
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller, count: { consumed.count }, target: 2)
        listView.setNeedsLayout()
        listView.layoutIfNeeded()
        let relAfter = try rowFrameMinY(rowID: turn2.presentationID, in: controller) - listView.contentOffset.y
        #expect(abs(relAfter - relBefore) <= 1.5)
        controller.teardown()
    }

    @Test @MainActor func rollbackAndDragCancelQueuedSendAndClearEntrance() async throws {
        let state = ChatTranscriptUIState()
        let controller = ChatTranscriptViewController(uiState: state)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        controller.view.layoutIfNeeded()

        func makeConfig(
            scope: String = "c1::s1", chat: Chat, jumpNonce: Int = 0, intent: LocalSendIntent? = nil
        ) -> ChatTranscriptCollectionView {
            ChatTranscriptCollectionView(
                scopeKey: scope, chat: chat, isConnected: true,
                hasMeasuredComposerInset: true, composerInset: 60,
                jumpToBottomNonce: jumpNonce, pendingLocalSendIntent: intent, reduceMotion: true, uiState: state,
                loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {},
                onRefresh: {}, onConsumeLocalSendIntent: { _ in },
                onReturnButtonVisibilityChange: { _ in }
            )
        }

        // Queue intent while snapshot is in flight, then nil intent (rollback) clears queue.
        controller.isApplyingSnapshot = true
        let intentA = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "da", userPresentationID: "local:da:user"
        )
        controller.apply(makeConfig(chat: Chat(), intent: intentA))
        #expect(controller.queuedSendIntent?.intent.attemptID == intentA.attemptID)
        controller.apply(makeConfig(chat: Chat(), intent: nil))
        #expect(controller.queuedSendIntent == nil)

        // Manual drag cancels queued intent and any active entrance animation.
        let intentB = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "db", userPresentationID: "local:db:user"
        )
        controller.apply(makeConfig(chat: Chat(), intent: intentB))
        #expect(controller.queuedSendIntent?.intent.attemptID == intentB.attemptID)
        if let listView = controller.collectionView { controller.scrollViewWillBeginDragging(listView) }
        #expect(controller.queuedSendIntent == nil)
        #expect(controller.activeEntranceAnimator == nil)

        // Newest explicit action wins: newer jump clears older send; newer send clears older jump.
        let intentC = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "dc", userPresentationID: "local:dc:user"
        )
        controller.apply(makeConfig(chat: Chat(), jumpNonce: 0, intent: intentC))
        controller.apply(makeConfig(chat: Chat(), jumpNonce: 1, intent: intentC))
        #expect(controller.pendingJump?.nonce == 1)
        #expect(controller.queuedSendIntent == nil)
        controller.isApplyingSnapshot = false
        controller.teardown()
    }

    @Test @MainActor func passiveDidScrollPreservesOffsetAndDragUpdatesDuringSnapshot() async throws {
        let state = ChatTranscriptUIState()
        let controller = ChatTranscriptViewController(uiState: state)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        controller.view.layoutIfNeeded()

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = (0..<20).map {
            ChatMessage(role: "user", id: "u\($0)", content: [.text("Message line \($0) with text")])
        }
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller, count: { 1 }, target: 1)

        let listView = try #require(controller.collectionView)
        // Record a deliberate user scroll position.
        controller.scrollViewWillBeginDragging(listView)
        let targetY = max(0, listView.contentOffset.y - 60)
        listView.contentOffset.y = targetY
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        let saved = try #require(controller.preservedReadingOffsetY)
        #expect(abs(saved - targetY) <= 1.0)

        // Passive UIKit didScroll (not dragging) must NOT overwrite preservedReadingOffsetY.
        listView.contentOffset.y = max(0, saved - 50)
        controller.scrollViewDidScroll(listView)
        #expect(controller.preservedReadingOffsetY == saved)

        // Active user drag during an in-flight snapshot DOES update preservedReadingOffsetY.
        controller.isApplyingSnapshot = true
        controller.scrollViewWillBeginDragging(listView)
        let draggedY = max(0, saved - 40)
        listView.contentOffset.y = draggedY
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        controller.isApplyingSnapshot = false
        #expect(abs((controller.preservedReadingOffsetY ?? -1) - draggedY) <= 1.0)

        // Normal-motion send starts cell entrance animator and drag cancels it immediately.
        let turn = LocalUserTurn(draftID: "d-anim", text: "Animated send", imagePreviews: [])
        chat.upsertLocalTurn(turn)
        controller.apply(makeConfig(state: state, chat: chat, intent: makeIntent(turn), reduceMotion: false))
        try await awaitSettled(controller, count: { 1 }, target: 1)
        #expect(controller.activeEntranceAnimator != nil)
        controller.scrollViewWillBeginDragging(listView)
        #expect(controller.activeEntranceAnimator == nil)
        controller.teardown()
    }

    @Test @MainActor func flickThenSendAnchorsWhileSendThenDragCancels() async throws {
        let state = ChatTranscriptUIState()
        let controller = ChatTranscriptViewController(uiState: state)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        controller.view.layoutIfNeeded()
        let listView = try #require(controller.collectionView)

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = (0..<12).map {
            ChatMessage(role: "user", id: "m\($0)", content: [.text("Older message \($0)")])
        }
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller, count: { 1 }, target: 1)

        // 1) Flick then Send: manual scroll is still active (decelerating) when Send arrives; Send must anchor.
        controller.scrollViewWillBeginDragging(listView)
        listView.contentOffset.y = 0
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        #expect(controller.scrollState.isUserDragging)

        var consumed: [UUID] = []
        let flickTurn = LocalUserTurn(draftID: "d-flick", text: "After flick", imagePreviews: [])
        chat.upsertLocalTurn(flickTurn)
        controller.apply(makeConfig(state: state, chat: chat, intent: makeIntent(flickTurn)) { consumed.append($0) })
        try await awaitSettled(controller, count: { consumed.count }, target: 1)
        #expect(consumed == [flickTurn.attemptID])
        let expY = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: try rowFrameMinY(rowID: flickTurn.presentationID, in: controller),
            topInset: listView.adjustedContentInset.top
        )
        #expect(abs(listView.contentOffset.y - expY) <= 1.0)

        // 2) Send then drag: subsequent drag cancels queued intent and leaves user offset undisturbed.
        controller.isApplyingSnapshot = true
        let dragTurn = LocalUserTurn(draftID: "d-drag", text: "Cancelled by drag", imagePreviews: [])
        chat.upsertLocalTurn(dragTurn)
        controller.apply(makeConfig(state: state, chat: chat, intent: makeIntent(dragTurn)) { consumed.append($0) })
        controller.scrollViewWillBeginDragging(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        controller.isApplyingSnapshot = false
        controller.onSnapshotApplied()
        #expect(controller.queuedSendIntent == nil && controller.scrollState.operation == .idle)
        controller.teardown()
    }
}
