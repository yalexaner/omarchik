import Foundation
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    @MainActor
    private struct KeyboardHostFixture {
        let controller: ChatTranscriptViewController
        let container: UIViewController
        let window: UIWindow?
        let center: NotificationCenter

        func setControllerHeight(_ height: CGFloat) {
            controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: height)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            controller.collectionView?.layoutIfNeeded()
        }

        func screenKeyboardFrame(overlap: CGFloat) -> CGRect {
            let local = CGRect(x: 0, y: 700 - overlap, width: 390, height: max(overlap, 306))
            return window.map { $0.convert(local, to: $0.screen.coordinateSpace) } ?? local
        }

        func postKeyboard(_ name: Notification.Name, begin: CGFloat? = nil, end: CGFloat) {
            var info: [AnyHashable: Any] = [UIResponder.keyboardFrameEndUserInfoKey: screenKeyboardFrame(overlap: end)]
            if let begin { info[UIResponder.keyboardFrameBeginUserInfoKey] = screenKeyboardFrame(overlap: begin) }
            center.post(name: name, object: nil, userInfo: info)
        }

        func postWillChange(from begin: CGFloat, to end: CGFloat) {
            postKeyboard(UIResponder.keyboardWillChangeFrameNotification, begin: begin, end: end)
        }
        func postDidChange(to end: CGFloat) {
            postKeyboard(UIResponder.keyboardDidChangeFrameNotification, end: end)
        }
        func openKeyboard(overlap: CGFloat = 306) {
            postWillChange(from: 0, to: overlap)
            setControllerHeight(700 - overlap)
            postDidChange(to: overlap)
        }
        func tearDown() {
            controller.teardown()
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            window?.isHidden = true
            window?.rootViewController = nil
        }
    }

    @MainActor
    private func makeKeyboardHost(state: ChatTranscriptUIState) -> KeyboardHostFixture {
        let frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        let (center, container, controller) = (
            NotificationCenter(), UIViewController(), ChatTranscriptViewController(uiState: state)
        )
        controller.keyboardNotificationCenter = center
        container.addChild(controller)
        (container.view.frame, controller.view.frame) = (frame, frame)
        container.view.addSubview(controller.view)
        controller.didMove(toParent: container)
        let window: UIWindow? = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first.map { scene in
                let hosted = UIWindow(windowScene: scene)
                (hosted.frame, hosted.rootViewController, hosted.isHidden) = (frame, container, false)
                return hosted
            }
        container.view.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        return KeyboardHostFixture(controller: controller, container: container, window: window, center: center)
    }

    @MainActor
    private func waitForAnchor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func makeAnchorConfig(
        scope: String = "c1::s1", state: ChatTranscriptUIState, chat: Chat,
        composerInset: CGFloat = 60, resting: CGFloat? = 60, intent: LocalSendIntent? = nil
    ) -> ChatTranscriptCollectionView {
        ChatTranscriptCollectionView(
            scopeKey: scope, chat: chat, isConnected: true, hasMeasuredComposerInset: true,
            composerInset: composerInset, restingComposerInset: resting,
            pendingLocalSendIntent: intent, reduceMotion: true, uiState: state,
            loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {}, onRefresh: {},
            onConsumeLocalSendIntent: { _ in }
        )
    }

    @MainActor
    private func awaitAnchorSettled(_ controller: ChatTranscriptViewController) async throws {
        try await waitForAnchor {
            !controller.isApplyingSnapshot && controller.scrollState.operation == .idle
                && controller.nextPendingConfig == nil && controller.sendDispatchTask == nil
                && controller.spacerReconcileTask == nil && !controller.needsSpacerAnchorReconcile
        }
    }

    @MainActor
    private func anchorRowTopOffset(
        rowID: String, scope: String = "c1::s1", in controller: ChatTranscriptViewController
    ) throws -> CGFloat {
        let listView = try #require(controller.collectionView)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: scope, id: rowID)))
        let attrs = try #require(listView.layoutAttributesForItem(at: path))
        return attrs.frame.minY - listView.contentOffset.y - listView.adjustedContentInset.top
    }

    private func makeTwoTurnBaseChat(turnOneLines: Int = 6) -> Chat {
        let body = (1...turnOneLines).map { "Turn one line \($0) pushing Turn 2 below top." }.joined(separator: "\n")
        return Chat(
            messages: [
                ChatMessage(role: "user", id: "u1", content: [.text("First prompt")]),
                ChatMessage(role: "assistant", id: "a1", content: [.text(body)], runId: "r1", stopReason: "stop")
            ],
            hasCompletedInitialLoad: true
        )
    }

    private func makeSendIntent(_ turn: LocalUserTurn) -> LocalSendIntent {
        .init(
            sessionKey: "s1", attemptID: turn.attemptID, draftID: turn.draftID, userPresentationID: turn.presentationID)
    }

    @Test @MainActor func tallComposerCollapseAndHistoryEchoPreservesSendAnchorWithoutDoubleAdding() async throws {
        let state = ChatTranscriptUIState()
        let host = makeKeyboardHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = makeTwoTurnBaseChat()
        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 148))
        try await awaitAnchorSettled(controller)
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two prompt from tall composer", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 148, intent: makeSendIntent(turn2)))
        try await awaitAnchorSettled(controller)
        #expect(controller.spacerAnchor == .init(rowID: turn2.presentationID, sendGeneration: 0))
        #expect(abs((try anchorRowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        // Simultaneous .accepted composer shrink (148 -> 60) + history echo + short reply.
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text("Short reply.")], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 60))
        #expect(controller.lastComposerInset == 148 && controller.scheduledConfig != nil)
        try await awaitAnchorSettled(controller)

        let expected = try #require(controller.measuredSendTarget(rowID: turn2.presentationID, in: listView))
        #expect(controller.lastComposerInset == 60 && controller.spacerAnchor?.rowID == turn2.presentationID)
        #expect(abs((try anchorRowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
        #expect(abs(controller.footerSpacerHeight - expected.spacerHeight) <= 1.0)
    }

    @Test @MainActor func boundsOnlyKeyboardShowHideRetainsZeroDeficitAnchorAndHandlesCancelledHide() async throws {
        let state = ChatTranscriptUIState()
        let host = makeKeyboardHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = makeTwoTurnBaseChat()
        controller.apply(makeAnchorConfig(state: state, chat: chat))
        try await awaitAnchorSettled(controller)
        host.openKeyboard()
        #expect(abs(listView.adjustedContentInset.bottom - controller.view.safeAreaInsets.bottom) <= 0.5)
        #expect(abs(listView.adjustedContentInset.bottom - 60) <= 0.5)

        // Turn 2 + short reply fills 334 pt keyboard-open bounds -> initial zero deficit, anchor retained.
        let reply = (1...14).map { "Short reply line \($0) filling keyboard viewport." }.joined(separator: "\n")
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two zero deficit", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        chat.messages.append(
            ChatMessage(role: "assistant", id: "a2", content: [.text(reply)], runId: "d2", stopReason: "stop")
        )
        controller.apply(makeAnchorConfig(state: state, chat: chat, intent: makeSendIntent(turn2)))
        try await awaitAnchorSettled(controller)
        #expect(controller.footerSpacerHeight == 0 && controller.spacerAnchor?.rowID == turn2.presentationID)
        controller.clearSettledSpacerIfSafe()
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID)

        // Cancelled interactive hide pre-reserves then reconciles back to 0 while keeping spacerAnchor.
        host.postWillChange(from: 306, to: 0)
        #expect(controller.footerSpacerHeight > 100)
        host.postWillChange(from: 140, to: 306)
        host.postDidChange(to: 306)
        try await awaitAnchorSettled(controller)
        #expect(controller.footerSpacerHeight == 0 && controller.spacerAnchor?.rowID == turn2.presentationID)

        // Full keyboard hide preserves offset without clamp and pins Turn 2 at 12 pt.
        let offsetBeforeHide = listView.contentOffset.y
        host.postWillChange(from: 306, to: 0)
        #expect(controller.footerSpacerHeight > 100)
        host.setControllerHeight(700)
        #expect(abs(listView.contentOffset.y - offsetBeforeHide) <= 1.0)
        host.postDidChange(to: 0)
        try await awaitAnchorSettled(controller)
        #expect(abs(listView.adjustedContentInset.bottom - 60) <= 0.5 && controller.footerSpacerHeight > 100)
        #expect(abs((try anchorRowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func manualPullDownDragDuringKeyboardHidePreservesDisplacementWithoutClamp() async throws {
        let state = ChatTranscriptUIState()
        let host = makeKeyboardHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = makeTwoTurnBaseChat(turnOneLines: 14)
        controller.apply(makeAnchorConfig(state: state, chat: chat))
        try await awaitAnchorSettled(controller)
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two before pull down", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(makeAnchorConfig(state: state, chat: chat, intent: makeSendIntent(turn2)))
        try await awaitAnchorSettled(controller)
        let anchorOffset = listView.contentOffset.y
        #expect(anchorOffset > 140)

        // Pull down 120 pt into Turn 1 during a 306 pt keyboard dismissal -> zero 186 pt clamp, no snap back.
        controller.scrollViewWillBeginDragging(listView)
        let draggedOffset = anchorOffset - 120
        listView.setContentOffset(CGPoint(x: 0, y: draggedOffset), animated: false)
        controller.scrollViewDidScroll(listView)

        host.postWillChange(from: 306, to: 0)
        host.setControllerHeight(700)
        #expect(abs(listView.contentOffset.y - draggedOffset) <= 1.0)

        host.postDidChange(to: 0)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        try await awaitAnchorSettled(controller)
        #expect(abs(listView.contentOffset.y - draggedOffset) <= 1.0)
        #expect(controller.spacerAnchor?.sendGeneration != controller.scrollState.userInteractionGeneration)
    }

    @Test @MainActor func dynamicTypeRestingComposerAndUnknownKeyboardGateSpacerRetirement() async throws {
        let state = ChatTranscriptUIState()
        let host = makeKeyboardHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller

        var chat = makeTwoTurnBaseChat()
        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 148, resting: 88))
        try await awaitAnchorSettled(controller)

        let turn2 = LocalUserTurn(draftID: "d2", text: "Dynamic type turn", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            makeAnchorConfig(state: state, chat: chat, composerInset: 148, resting: 88, intent: makeSendIntent(turn2))
        )
        try await awaitAnchorSettled(controller)
        #expect(controller.footerSpacerHeight > 0)

        // Settled long reply while composer > resting (148 > 88) holds; resting 88 (> 72 pt) retires cleanly.
        let longBody = (1...36).map { "Long settled paragraph \($0) exceeding viewport." }.joined(separator: "\n\n")
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text(longBody)], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 148, resting: 88))
        try await awaitAnchorSettled(controller)
        #expect(controller.footerSpacerHeight > 0 && controller.spacerAnchor != nil)

        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 88, resting: 88))
        try await awaitAnchorSettled(controller)
        #expect(controller.footerSpacerHeight == 0 && controller.spacerAnchor == nil)

        // Unknown keyboard (window == nil) holds retirement until attached to a resting window.
        let detachedState = ChatTranscriptUIState()
        let detached = ChatTranscriptViewController(uiState: detachedState)
        detached.loadViewIfNeeded()
        detached.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        detached.view.layoutIfNeeded()
        defer { detached.teardown() }
        detached.apply(makeAnchorConfig(state: detachedState, chat: chat, composerInset: 88, resting: 88))
        try await awaitAnchorSettled(detached)
        detached.spacerAnchor = .init(rowID: turn2.presentationID, sendGeneration: 0)
        detached.applySpacerSnapshot(height: 180)
        try await awaitAnchorSettled(detached)
        detached.clearSettledSpacerIfSafe()
        #expect(detached.footerSpacerHeight == 180 && detached.spacerAnchor != nil)

        host.window?.rootViewController = detached
        detached.view.layoutIfNeeded()
        #expect(detached.view.window != nil)
        detached.clearSettledSpacerIfSafe()
        try await awaitAnchorSettled(detached)
        #expect(detached.footerSpacerHeight == 0 && detached.spacerAnchor == nil)
    }

    @Test @MainActor func prependAsyncMeasurementAndDecelerationEndRetireSpacerSafely() async throws {
        let state = ChatTranscriptUIState()
        let host = makeKeyboardHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = makeTwoTurnBaseChat()
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two for prepend", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(makeAnchorConfig(state: state, chat: chat, intent: makeSendIntent(turn2)))
        try await awaitAnchorSettled(controller)
        let spacerAtSend = controller.footerSpacerHeight
        #expect(spacerAtSend > 0)

        // Prepend shifts anchor minY dynamically so short reply never falsely retires spacer.
        for idx in 0..<4 {
            chat.messages.insert(ChatMessage(role: "user", id: "old-\(idx)", content: [.text("Older \(idx)")]), at: 0)
        }
        controller.apply(makeAnchorConfig(state: state, chat: chat))
        try await awaitAnchorSettled(controller)
        #expect(controller.footerSpacerHeight == spacerAtSend && controller.spacerAnchor != nil)

        // Async Markdown measurement while decelerating & viewing inside extra spacer holds retirement.
        let longBody = (1...32).map { "Async measured paragraph \($0) with detail." }.joined(separator: "\n\n")
        controller.scrollViewWillBeginDragging(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text(longBody)], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        controller.apply(makeAnchorConfig(state: state, chat: chat))
        try await awaitAnchorSettled(controller)
        let assistantID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: assistantID, child: "prose-0"))
        try await waitForAnchor { markdown.displayedSource == ChatMarkdownSource(text: longBody) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(controller.footerSpacerHeight == spacerAtSend)

        // Inside extra spacer range: ending deceleration keeps spacer intact.
        listView.layoutIfNeeded()
        listView.setContentOffset(
            CGPoint(x: 0, y: controller.currentViewport(listView).maximumOffsetY), animated: false)
        controller.scrollViewDidEndDecelerating(listView)
        #expect(controller.footerSpacerHeight == spacerAtSend && controller.spacerAnchor != nil)

        // Back above realContentEndY: ending deceleration retires cleanly with zero offset jump.
        let safeOffset = controller.currentViewport(listView).targetOffsetForRealBottom - 40
        listView.setContentOffset(CGPoint(x: 0, y: safeOffset), animated: false)
        controller.scrollViewWillBeginDragging(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        controller.scrollViewDidEndDecelerating(listView)
        try await awaitAnchorSettled(controller)
        #expect(controller.footerSpacerHeight == 0 && controller.spacerAnchor == nil)
        #expect(abs(listView.contentOffset.y - safeOffset) <= 0.5)
    }

    @Test @MainActor func scopeSwitchAndRemovedAnchorSkipComposerShrinkPreflight() async throws {
        let state = ChatTranscriptUIState()
        let host = makeKeyboardHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller

        var chat = makeTwoTurnBaseChat()
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two rollback", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 148, intent: makeSendIntent(turn2)))
        try await awaitAnchorSettled(controller)
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID)

        // Removed anchor + composer shrink skips preflight and clears spacer cleanly.
        chat.removeLocalTurn(draftID: turn2.draftID)
        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 60))
        #expect(
            controller.scheduledConfig == nil && controller.spacerAnchor == nil && controller.footerSpacerHeight == 0)
        try await awaitAnchorSettled(controller)

        // Scope switch + composer shrink skips preflight and resets cleanly.
        let turn3 = LocalUserTurn(draftID: "d3", text: "Turn three before scope switch", imagePreviews: [])
        chat.upsertLocalTurn(turn3)
        controller.apply(makeAnchorConfig(state: state, chat: chat, composerInset: 148, intent: makeSendIntent(turn3)))
        try await awaitAnchorSettled(controller)
        #expect(controller.spacerAnchor?.rowID == turn3.presentationID)
        let other = makeTwoTurnBaseChat()
        controller.apply(makeAnchorConfig(scope: "c1::s2", state: state, chat: other, composerInset: 60))
        #expect(
            controller.scheduledConfig == nil && controller.lastScopeKey == "c1::s2" && controller.spacerAnchor == nil)
        try await awaitAnchorSettled(controller)
        #expect(controller.footerSpacerHeight == 0)
    }
}
