import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TranscriptAnchorTests {
    @MainActor
    private func makeConfig(
        scope: String = "c1::s1", state: ChatTranscriptUIState, chat: Chat,
        intent: LocalSendIntent? = nil,
        reduceMotion: Bool = true, onConsume: @escaping (UUID) -> Void = { _ in }
    ) -> ChatTranscriptCollectionView {
        ChatTranscriptCollectionView(
            scopeKey: scope, chat: chat, isConnected: true,
            hasMeasuredComposerInset: true, composerInset: 60,
            pendingLocalSendIntent: intent, reduceMotion: reduceMotion, uiState: state,
            loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {},
            onRefresh: {}, onConsumeLocalSendIntent: onConsume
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
    private func awaitSettled(
        _ controller: ChatTranscriptViewController, count: () -> Int = { 1 }, target: Int = 1
    ) async throws {
        for _ in 0..<80 {
            let idle = !controller.isApplyingSnapshot && controller.scrollState.operation == .idle
            if idle, controller.sendDispatchTask == nil, count() >= target { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        let state = "applying=\(controller.isApplyingSnapshot), op=\(controller.scrollState.operation)"
        Issue.record("Timed out awaiting settled transcript (\(state), count=\(count())/\(target))")
        throw GatewayError.timedOut
    }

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

    @MainActor
    private func rowFrameMinY(
        rowID: String, scope: String = "c1::s1", in controller: ChatTranscriptViewController
    ) throws -> CGFloat {
        let listView = try #require(controller.collectionView)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: scope, id: rowID)))
        return try #require(listView.layoutAttributesForItem(at: path)).frame.minY
    }

    private func makeIntent(_ turn: LocalUserTurn) -> LocalSendIntent {
        LocalSendIntent(
            sessionKey: "s1", attemptID: turn.attemptID, draftID: turn.draftID,
            userPresentationID: turn.presentationID
        )
    }

    @Test @MainActor func coldOpenShortChatStaysTopAlignedAndLongChatJumpsToBottom() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        // Short chat opens top-aligned at -topInset with zero spacer and no return button.
        var shortChat = Chat()
        shortChat.hasCompletedInitialLoad = true
        shortChat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Ping")]),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Pong")], runId: "r1", stopReason: "stop")
        ]
        controller.apply(makeConfig(scope: "c1::short", state: state, chat: shortChat))
        try await awaitSettled(controller)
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
        controller.apply(makeConfig(scope: "c1::long", state: state, chat: longChat))
        try await awaitSettled(controller)
        let longViewport = controller.currentViewport(listView)
        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(longViewport.targetOffsetForRealBottom > longViewport.minimumOffsetY + 20)
        #expect(abs(listView.contentOffset.y - longViewport.targetOffsetForRealBottom) <= 1.5)
        #expect(!controller.scrollState.showReturnButton)

        // Reopening short chat resets cleanly to top-aligned with zero spacer.
        controller.apply(makeConfig(scope: "c1::short-reopen", state: state, chat: shortChat))
        try await awaitSettled(controller)
        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 0.5)
    }

    @Test @MainActor func turnOneUsesZeroSpacerAndTurnTwoPersistsSpacerAcrossShortReply() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)
        var consumed: [UUID] = []

        // Turn 1 send: zero spacer, stays at -topInset.
        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        let turn1 = LocalUserTurn(draftID: "d1", text: "First short", imagePreviews: [])
        chat.upsertLocalTurn(turn1)
        controller.apply(makeConfig(state: state, chat: chat, intent: makeIntent(turn1)) { consumed.append($0) })
        try await awaitSettled(controller, count: { consumed.count }, target: 1)

        #expect(consumed == [turn1.attemptID] && controller.scrollState.operation == .idle)
        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 1.0)

        // Turn 2 send: dedicated .spacer section inserted, Turn 2 anchored at top, pill hidden.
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
        #expect(controller.footerSpacerHeight > 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main, .spacer])
        #expect(controller.dataSource?.snapshot().itemIdentifiers(inSection: .spacer) == [.spacer(scope: "c1::s1")])
        let minY2 = try rowFrameMinY(rowID: turn2.presentationID, in: controller)
        let exp2 = TranscriptFooterGeometry.sendToTopTargetOffset(
            anchorMinY: minY2, topInset: listView.adjustedContentInset.top
        )
        #expect(abs(listView.contentOffset.y - exp2) <= 1.0)
        #expect(!controller.scrollState.showReturnButton)

        // Short reply finishes: trailing spacer persists and pill stays hidden.
        let spacerBeforeReply = controller.footerSpacerHeight
        chat.messages.append(
            ChatMessage(role: "user", id: "u2", content: [.text("Second short")], idempotencyKey: "d2:user")
        )
        chat.messages.append(
            ChatMessage(role: "assistant", id: "a2", content: [.text("Another pong.")], runId: "d2", stopReason: "stop")
        )
        chat.localTurns = []
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller, count: { consumed.count }, target: 2)
        #expect(controller.footerSpacerHeight == spacerBeforeReply)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main, .spacer])
        #expect(!controller.scrollState.showReturnButton)
    }

    @Test @MainActor func prependPreservesAnchoredTurnAndJumpToBottomClearsSpacer() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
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
        controller.apply(makeConfig(state: state, chat: chat, intent: makeIntent(turn2)) { consumed.append($0) })
        try await awaitSettled(controller, count: { consumed.count }, target: 1)
        #expect(controller.footerSpacerHeight > 0)

        let relBefore = try rowFrameMinY(rowID: turn2.presentationID, in: controller) - listView.contentOffset.y
        chat.messages.insert(
            ChatMessage(role: "user", id: "older-0", content: [.text("Older history row inserted above")]), at: 0
        )
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller, count: { consumed.count }, target: 1)
        listView.setNeedsLayout()
        listView.layoutIfNeeded()
        let relAfter = try rowFrameMinY(rowID: turn2.presentationID, in: controller) - listView.contentOffset.y
        #expect(abs(relAfter - relBefore) <= 1.5)

        controller.requestJumpToBottom()
        try await awaitSettled(controller, count: { consumed.count }, target: 1)
        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
    }

    @Test @MainActor func streamingNeverStealsScrollAndSettledLongReplyClearsSpacerOnce() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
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
        controller.apply(makeConfig(state: state, chat: chat, intent: makeIntent(turn2)) { consumed.append($0) })
        try await awaitSettled(controller, count: { consumed.count }, target: 1)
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
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller)
        try await awaitContentBeyondAnchor(controller, in: listView)

        #expect(controller.footerSpacerHeight == spacerAtSend)
        #expect(abs(listView.contentOffset.y - scrolledUpOffset) <= 0.5)
        #expect(controller.scrollState.showReturnButton)

        // Park back at Turn 2 anchor (unobscuredBottomY <= realContentEndY) and settle long reply:
        // spacer clears once with zero offset shift.
        listView.contentOffset.y = anchorOffset
        controller.scrollViewDidScroll(listView)
        chat.run = nil
        chat.messages.append(
            ChatMessage(role: "user", id: "u2", content: [.text("Turn two")], idempotencyKey: "d2:user")
        )
        chat.messages.append(
            ChatMessage(role: "assistant", id: "a2", content: [.text(longProse)], runId: "d2", stopReason: "stop")
        )
        chat.localTurns = []
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller)

        #expect(controller.footerSpacerHeight == 0)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - anchorOffset) <= 0.5)
    }

    @Test @MainActor func rollbackAndDragCancelQueuedSendAndClearEntrance() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        var chat = Chat(
            messages: (0..<6).map { ChatMessage(role: "user", id: "m\($0)", content: [.text("Message \($0)")]) })
        chat.hasCompletedInitialLoad = true
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller)

        // Queue intent while snapshot is in flight, then nil intent (rollback) clears queue.
        controller.isApplyingSnapshot = true
        let intentA = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "da", userPresentationID: "local:da:user")
        controller.apply(makeConfig(state: state, chat: chat, intent: intentA))
        #expect(controller.queuedSendIntent?.intent.attemptID == intentA.attemptID)
        controller.apply(makeConfig(state: state, chat: chat, intent: nil))
        #expect(controller.queuedSendIntent == nil)

        // Manual drag cancels queued intent and any active entrance animation.
        let intentB = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "db", userPresentationID: "local:db:user")
        controller.apply(makeConfig(state: state, chat: chat, intent: intentB))
        #expect(controller.queuedSendIntent?.intent.attemptID == intentB.attemptID)
        controller.scrollViewWillBeginDragging(listView)
        #expect(controller.queuedSendIntent == nil && controller.activeEntranceAnimator == nil)

        // Newest explicit action wins: newer jump clears older send.
        let intentC = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "dc", userPresentationID: "local:dc:user")
        controller.apply(makeConfig(state: state, chat: chat, intent: intentC))
        controller.requestJumpToBottom()
        #expect(controller.pendingJump?.scopeKey == "c1::s1" && controller.queuedSendIntent == nil)
        controller.pendingJump = nil
        controller.isApplyingSnapshot = false

        // Normal-motion send starts cell entrance animator and drag cancels it immediately.
        var consumed: [UUID] = []
        let turn = LocalUserTurn(draftID: "d-anim", text: "Animated send", imagePreviews: [])
        chat.upsertLocalTurn(turn)
        controller.apply(
            makeConfig(state: state, chat: chat, intent: makeIntent(turn), reduceMotion: false) { consumed.append($0) }
        )
        try await awaitSettled(controller, count: { consumed.count }, target: 1)
        #expect(controller.activeEntranceAnimator?.duration == 0.26)
        controller.scrollViewWillBeginDragging(listView)
        #expect(controller.activeEntranceAnimator == nil)
    }

    @Test @MainActor func flickThenSendAnchorsWhileSendThenDragCancels() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = (0..<12).map {
            ChatMessage(role: "user", id: "m\($0)", content: [.text("Older message \($0)")])
        }
        controller.apply(makeConfig(state: state, chat: chat))
        try await awaitSettled(controller)

        // 1) Flick then Send: deceleration is active when Send arrives; Send must anchor.
        controller.scrollViewWillBeginDragging(listView)
        listView.contentOffset.y = 0
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        #expect(!controller.scrollState.isUserDragging && controller.scrollState.isDecelerating)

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
    }
}
