import Foundation
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    @MainActor
    struct ReviewHost {
        let controller: ChatTranscriptViewController
        let container: UIViewController
        let window: UIWindow
        let center: NotificationCenter

        func setHeight(_ height: CGFloat) {
            controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: height)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            controller.collectionView?.layoutIfNeeded()
        }

        func post(_ name: Notification.Name, begin: CGFloat? = nil, end: CGFloat) {
            let local: (CGFloat) -> CGRect = { CGRect(x: 0, y: 700 - $0, width: 390, height: max($0, 306)) }
            let endRect = window.convert(local(end), to: window.screen.coordinateSpace)
            var info: [AnyHashable: Any] = [UIResponder.keyboardFrameEndUserInfoKey: endRect]
            if let begin {
                info[UIResponder.keyboardFrameBeginUserInfoKey] = window.convert(
                    local(begin), to: window.screen.coordinateSpace
                )
            }
            center.post(name: name, object: nil, userInfo: info)
        }

        func openKeyboard(overlap: CGFloat = 306) {
            post(UIResponder.keyboardWillChangeFrameNotification, begin: 0, end: overlap)
            setHeight(700 - overlap)
            post(UIResponder.keyboardDidChangeFrameNotification, end: overlap)
        }

        func tearDown() {
            controller.teardown()
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    @MainActor
    func makeReviewHost(state: ChatTranscriptUIState, initialHeight: CGFloat = 700) throws -> ReviewHost {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (center, container, controller) = (
            NotificationCenter(), UIViewController(), ChatTranscriptViewController(uiState: state)
        )
        controller.keyboardNotificationCenter = center
        container.addChild(controller)
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: initialHeight)
        container.view.addSubview(controller.view)
        controller.didMove(toParent: container)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        window.rootViewController = container
        window.isHidden = false
        container.view.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        return ReviewHost(controller: controller, container: container, window: window, center: center)
    }

    @MainActor
    func reviewConfig(
        state: ChatTranscriptUIState, chat: Chat, intent: LocalSendIntent? = nil
    ) -> ChatTranscriptCollectionView {
        ChatTranscriptCollectionView(
            scopeKey: "c1::s1", chat: chat, isConnected: true, hasMeasuredComposerInset: true,
            composerInset: 60, restingComposerInset: 60, pendingLocalSendIntent: intent, reduceMotion: true,
            uiState: state, loadImage: { _, _, _ in Data() }, onOpenImage: { _ in },
            onLoadEarlier: {}, onRefresh: {}, onConsumeLocalSendIntent: { _ in }
        )
    }

    @MainActor
    func awaitReviewSettled(_ controller: ChatTranscriptViewController) async throws {
        try await waitForReview {
            !controller.isApplyingSnapshot && controller.scrollState.operation == .idle
                && controller.nextPendingConfig == nil && controller.sendDispatchTask == nil
                && controller.spacerReconcileTask == nil && !controller.needsSpacerAnchorReconcile
                && controller.pendingTerminalAnchorRowIDs.isEmpty && controller.terminalAnchorSettleTask == nil
                && controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
        }
    }

    @MainActor
    func waitForReview(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    func rowTopOffset(rowID: String, in controller: ChatTranscriptViewController) throws -> CGFloat {
        let listView = try #require(controller.collectionView)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: rowID)))
        let attrs = try #require(listView.layoutAttributesForItem(at: path))
        return attrs.frame.minY - listView.contentOffset.y - listView.adjustedContentInset.top
    }

    @MainActor
    func rowHeight(rowID: String, in controller: ChatTranscriptViewController) throws -> CGFloat {
        let listView = try #require(controller.collectionView)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: rowID)))
        return try #require(listView.layoutAttributesForItem(at: path)).frame.height
    }

    func baseTwoTurnChat(lines: Int = 8) -> Chat {
        let body = (1...lines).map { "Turn one line \($0) pushing Turn 2 below top." }.joined(separator: "\n")
        return Chat(
            messages: [
                ChatMessage(role: "user", id: "u1", content: [.text("First prompt")], timestamp: 1_000),
                ChatMessage(role: "assistant", id: "a1", content: [.text(body)], runId: "r1", stopReason: "stop")
            ],
            hasCompletedInitialLoad: true
        )
    }

    func reviewIntent(_ turn: LocalUserTurn) -> LocalSendIntent {
        .init(
            sessionKey: "s1", attemptID: turn.attemptID, draftID: turn.draftID, userPresentationID: turn.presentationID)
    }

    func reviewDelta(_ runID: String, seq: Int, text: String, replace: Bool? = nil) -> ChatEvent {
        ChatEvent(
            sessionKey: "s1", runId: runID, seq: seq, state: .delta, phase: nil, deltaText: text,
            errorMessage: nil, stopReason: nil, replace: replace, message: nil
        )
    }

    func reviewFinal(_ runID: String, seq: Int, message: ChatMessage) -> ChatEvent {
        ChatEvent(
            sessionKey: "s1", runId: runID, seq: seq, state: .final, phase: nil, deltaText: nil,
            errorMessage: nil, stopReason: "stop", replace: nil, message: message
        )
    }

    @Test @MainActor func didChangeBeforeBoundsExpansionAndKeyboardOpenAttachPreserveAnchor() async throws {
        let mountedHost = try makeReviewHost(state: ChatTranscriptUIState(), initialHeight: 394)
        defer { mountedHost.tearDown() }
        mountedHost.controller.updateWindowKeyboardTracking()
        #expect(
            mountedHost.controller.keyboardState.isLayoutShortened
                && !mountedHost.controller.keyboardState.canRetireSpacer)
        #expect((mountedHost.controller.keyboardState.restingBoundsHeight ?? 0) >= 699)

        let state = ChatTranscriptUIState()
        let host = try makeReviewHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = baseTwoTurnChat()
        controller.apply(reviewConfig(state: state, chat: chat))
        try await awaitReviewSettled(controller)
        host.openKeyboard()

        let reply = (1...14).map { "Short reply line \($0) filling keyboard viewport." }.joined(separator: "\n")
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two early didChange", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        chat.messages.append(
            ChatMessage(role: "assistant", id: "a2", content: [.text(reply)], runId: "d2", stopReason: "stop"))
        controller.apply(reviewConfig(state: state, chat: chat, intent: reviewIntent(turn2)))
        try await awaitReviewSettled(controller)
        let offsetBeforeHide = listView.contentOffset.y

        host.post(UIResponder.keyboardWillChangeFrameNotification, begin: 306, end: 0)
        #expect(controller.footerSpacerHeight > 100)
        host.post(UIResponder.keyboardDidChangeFrameNotification, end: 0)
        try await awaitReviewSettled(controller)
        #expect(controller.keyboardState.isLayoutShortened && controller.spacerAnchor?.rowID == turn2.presentationID)
        #expect(controller.footerSpacerHeight > 100 && (controller.keyboardState.restingBoundsHeight ?? 0) >= 699)

        host.setHeight(700)
        #expect(abs(listView.contentOffset.y - offsetBeforeHide) <= 1.0)
        try await awaitReviewSettled(controller)
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID && controller.footerSpacerHeight > 100)
        #expect(abs((try rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func transientlyTallLivePreambleClearPreservesTurnTwoAnchorOffset() async throws {
        let state = ChatTranscriptUIState()
        let host = try makeReviewHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = baseTwoTurnChat()
        controller.apply(reviewConfig(state: state, chat: chat))
        try await awaitReviewSettled(controller)
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two multi-tool prompt", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        var run = StreamingReply(id: "d2")
        let tallPreamble = (1...24).map { "Temporary tool preamble line \($0) growing tall." }.joined(separator: "\n")
        run.apply(reviewDelta("d2", seq: 1, text: tallPreamble))
        chat.run = run
        controller.apply(reviewConfig(state: state, chat: chat, intent: reviewIntent(turn2)))
        try await awaitReviewSettled(controller)
        let turnID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await waitForReview { markdown.displayedSource?.text == tallPreamble }
        try await awaitReviewSettled(controller)

        host.post(UIResponder.keyboardWillChangeFrameNotification, begin: 306, end: 0)
        host.setHeight(700)
        host.post(UIResponder.keyboardDidChangeFrameNotification, end: 0)
        try await awaitReviewSettled(controller)
        #expect(abs((try rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        run.apply(reviewDelta("d2", seq: 2, text: "", replace: true))
        chat.run = run
        controller.apply(reviewConfig(state: state, chat: chat))
        try await awaitReviewSettled(controller)
        #expect(abs((try rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        let shortFinal = ChatMessage(
            role: "assistant", id: "a2", content: [.text("Short final.")], runId: "d2", stopReason: "stop")
        run.apply(reviewFinal("d2", seq: 3, message: shortFinal))
        chat.run = nil
        chat.messages.append(shortFinal)
        controller.apply(reviewConfig(state: state, chat: chat))
        try await waitForReview { markdown.displayedSource?.text == "Short final." && markdown.displayedIsSettled }
        try await awaitReviewSettled(controller)
        listView.layoutIfNeeded()
        #expect(abs((try rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func coalescedTallLiveClearAndShortFinalPreservesTurnTwoAnchorOffset() async throws {
        let state = ChatTranscriptUIState()
        let host = try makeReviewHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = baseTwoTurnChat()
        controller.apply(reviewConfig(state: state, chat: chat))
        try await awaitReviewSettled(controller)

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two direct short final", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        var run = StreamingReply(id: "d2")
        let tallPreamble = (1...24).map { "Tall live preamble line \($0) filling resting viewport." }.joined(
            separator: "\n")
        run.apply(reviewDelta("d2", seq: 1, text: tallPreamble))
        chat.run = run
        controller.apply(reviewConfig(state: state, chat: chat, intent: reviewIntent(turn2)))
        try await awaitReviewSettled(controller)
        let turnID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await waitForReview {
            listView.layoutIfNeeded()
            return markdown.displayedSource?.text == tallPreamble
                && (try? rowHeight(rowID: turnID, in: controller)) ?? 0 > 350
        }
        try await awaitReviewSettled(controller)
        let tallHeight = try rowHeight(rowID: turnID, in: controller)
        let tallTopOffset = try rowTopOffset(rowID: turn2.presentationID, in: controller)
        #expect(tallHeight > 350 && abs(tallTopOffset - 12) <= 1.0)

        run.apply(reviewDelta("d2", seq: 2, text: "", replace: true))
        let shortFinal = ChatMessage(
            role: "assistant", id: "a2", content: [.text("Short final.")], runId: "d2", stopReason: "stop")
        run.apply(reviewFinal("d2", seq: 3, message: shortFinal))
        chat.run = nil
        chat.messages.append(shortFinal)
        controller.apply(reviewConfig(state: state, chat: chat))
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID)

        try await waitForReview { markdown.displayedSource?.text == "Short final." && markdown.displayedIsSettled }
        try await awaitReviewSettled(controller)
        listView.layoutIfNeeded()
        let shortHeight = try rowHeight(rowID: turnID, in: controller)
        #expect(shortHeight < tallHeight - 200)
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID && controller.footerSpacerHeight > 100)
        #expect(abs((try rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test @MainActor func inFlightSnapshotDuringPullDownKeyboardHidePreventsClamp() async throws {
        try await assertPullDownKeyboardHidePreventsClamp(useSpacerSnapshot: false)
        try await assertPullDownKeyboardHidePreventsClamp(useSpacerSnapshot: true)
    }

    @MainActor
    private func assertPullDownKeyboardHidePreventsClamp(useSpacerSnapshot: Bool) async throws {
        let state = ChatTranscriptUIState()
        let host = try makeReviewHost(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = baseTwoTurnChat(lines: 14)
        controller.apply(reviewConfig(state: state, chat: chat))
        try await awaitReviewSettled(controller)
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two pull-down", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(reviewConfig(state: state, chat: chat, intent: reviewIntent(turn2)))
        try await awaitReviewSettled(controller)
        let anchorOffset = listView.contentOffset.y
        #expect(anchorOffset > 140)

        controller.scrollViewWillBeginDragging(listView)
        let draggedOffset = anchorOffset - 120
        listView.setContentOffset(CGPoint(x: 0, y: draggedOffset), animated: false)
        controller.scrollViewDidScroll(listView)

        var maxDrift: CGFloat = 0
        let observer = listView.observe(\.contentOffset, options: [.new]) { _, change in
            guard let offsetY = change.newValue?.y else { return }
            MainActor.assumeIsolated { maxDrift = max(maxDrift, abs(offsetY - draggedOffset)) }
        }
        defer { observer.invalidate() }

        if useSpacerSnapshot {
            let smallerSpacer = max(40, controller.footerSpacerHeight + 20)
            controller.applySpacerSnapshot(height: smallerSpacer)
        } else {
            chat.messages.append(
                ChatMessage(role: "assistant", id: "a2", content: [.text("Short")], runId: "d2", stopReason: "stop"))
            controller.apply(reviewConfig(state: state, chat: chat))
        }
        #expect(controller.isApplyingSnapshot)

        host.post(UIResponder.keyboardWillChangeFrameNotification, begin: 306, end: 0)
        #expect(controller.keyboardState.temporaryBottomReserveInset > 100)
        host.setHeight(700)
        #expect(abs(listView.contentOffset.y - draggedOffset) <= 1.0)

        host.post(UIResponder.keyboardDidChangeFrameNotification, end: 0)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        try await awaitReviewSettled(controller)
        #expect(maxDrift <= 1.0)
        #expect(controller.keyboardState.temporaryBottomReserveInset == 0 && listView.contentInset.bottom == 0)
        #expect(abs(listView.contentOffset.y - draggedOffset) <= 1.0)
    }
}
