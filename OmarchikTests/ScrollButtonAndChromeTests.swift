import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    private func makeLongChat(count: Int = 14) -> Chat {
        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = (0..<count).map { idx in
            ChatMessage(
                role: "user", id: "m-\(idx)",
                content: [.text("Transcript message \(idx) with enough text to scroll well past one viewport.")]
            )
        }
        return chat
    }

    @Test @MainActor func returnButtonHitTestingAccessibilityAndSafeAreaPosition() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let button = controller.returnButton

        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: makeLongChat()))
        try await TranscriptTestHost.awaitSettled(controller)
        controller.view.layoutIfNeeded()
        listView.layoutIfNeeded()

        // Bottom rest: pill hidden, hitTest passes through to collection view, last row unobscured.
        #expect(button.isHidden && button.alpha == 0 && button.superview === controller.view)
        let lastID = try #require(controller.lastItemIDs.last)
        let lastPath = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: lastID)))
        let lastFrame = try #require(listView.layoutAttributesForItem(at: lastPath)?.frame)
        #expect(lastFrame.maxY <= controller.unobscuredRect(in: listView).maxY + 1.0)

        // Scroll up past show threshold: pill appears 12 pt above safe area with >= 44 pt hit height.
        host.drag(to: -listView.adjustedContentInset.top)
        controller.view.layoutIfNeeded()

        #expect(!button.isHidden && button.alpha == 1 && button.frame.height >= 44)
        let expectedBottom = controller.view.safeAreaLayoutGuide.layoutFrame.maxY - 12
        #expect(abs(button.frame.maxY - expectedBottom) <= 1.0)

        let buttonCenter = controller.view.convert(
            CGPoint(x: button.bounds.midX, y: button.bounds.midY), from: button
        )
        let insideHit = controller.view.hitTest(buttonCenter, with: nil)
        #expect(insideHit != nil && (insideHit === button || insideHit?.isDescendant(of: button) == true))

        let outsidePoint = CGPoint(x: 24, y: 120)
        let outsideHit = controller.view.hitTest(outsidePoint, with: nil)
        #expect(outsideHit != nil && (outsideHit === listView || outsideHit?.isDescendant(of: listView) == true))

        // Accessibility activation immediately hides button and jumps to bottom.
        #expect(button.accessibilityLabel == "Scroll to bottom" && button.accessibilityActivate())
        #expect(button.isHidden && button.alpha == 0)
        try await TranscriptTestHost.awaitSettled(controller)
        let viewport = controller.currentViewport(listView)
        #expect(abs(listView.contentOffset.y - viewport.targetOffsetForRealBottom) <= 1.5)
        #expect(button.isHidden && !controller.scrollState.showReturnButton)
    }

    @Test @MainActor func midDecelerationTapJumpsImmediatelyAndSuppressesButtonDuringJump() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let button = controller.returnButton

        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: makeLongChat(), reduceMotion: false))
        try await TranscriptTestHost.awaitSettled(controller)

        // Flick upward into momentum deceleration: drag cleared, deceleration active, pill visible.
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: 0, y: -listView.adjustedContentInset.top), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        #expect(!controller.scrollState.isUserDragging && controller.scrollState.isDecelerating)
        #expect(controller.scrollState.showReturnButton && !button.isHidden)

        // Tapping pill during deceleration halts deceleration, hides immediately, and starts jumpToBottom.
        button.sendActions(for: .primaryActionTriggered)
        #expect(!controller.scrollState.isDecelerating && button.isHidden && button.alpha == 0)
        guard case .jumpToBottom = controller.scrollState.operation else {
            Issue.record("Expected active jumpToBottom operation")
            return
        }

        // Mid-jump scrollViewDidScroll far from bottom must not flicker pill back on.
        listView.contentOffset.y = -listView.adjustedContentInset.top
        controller.scrollViewDidScroll(listView)
        #expect(!controller.scrollState.showReturnButton && button.isHidden && button.alpha == 0)

        controller.scrollViewDidEndScrollingAnimation(listView)
        try await TranscriptTestHost.awaitSettled(controller)
        let viewport = controller.currentViewport(listView)
        #expect(abs(listView.contentOffset.y - viewport.targetOffsetForRealBottom) <= 1.5)
        #expect(button.isHidden && !controller.scrollState.showReturnButton)
    }

    @Test @MainActor func snapshotInFlightJumpClearsSendReserveAndDrainsCleanly() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = makeLongChat()
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)

        // 1) Tap during an in-flight structural snapshot queues pendingJump and drains on completion.
        host.drag(to: -listView.adjustedContentInset.top)
        chat.messages.append(ChatMessage(role: "user", id: "m-extra", content: [.text("New tail")]))
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        #expect(controller.isApplyingSnapshot)
        controller.requestJumpToBottom()
        #expect(controller.pendingJump != nil && controller.returnButton.isHidden)
        controller.scrollViewDidScroll(listView)
        #expect(!controller.scrollState.showReturnButton && controller.returnButton.isHidden)
        try await TranscriptTestHost.awaitSettled(controller)
        let afterStructural = controller.currentViewport(listView)
        #expect(
            controller.pendingJump == nil
                && abs(listView.contentOffset.y - afterStructural.targetOffsetForRealBottom) <= 1.5)

        // 2) Active send reserve + tap during an in-flight main-section snapshot clears reserve and lands at bottom.
        let turn = LocalUserTurn(draftID: "d-jump", text: "Anchored before pill jump", imagePreviews: [])
        chat.upsertLocalTurn(turn)
        controller.apply(
            TranscriptTestHost.makeConfig(state: state, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn)))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.bottomReserveInset > 0 && controller.sendAnchor?.rowID == turn.presentationID)

        host.drag(to: -listView.adjustedContentInset.top)
        chat.messages.append(
            ChatMessage(role: "assistant", id: "a-jump", content: [.text("Short reply")], runId: "d-jump"))
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        #expect(controller.isApplyingSnapshot)
        controller.requestJumpToBottom()
        #expect(controller.pendingJump != nil)
        try await TranscriptTestHost.awaitSettled(controller)
        let afterReserveJump = controller.currentViewport(listView)
        #expect(
            controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0
                && controller.sendAnchor == nil && controller.scrollState.operation == .idle)
        #expect(abs(listView.contentOffset.y - afterReserveJump.targetOffsetForRealBottom) <= 1.5)
    }

    @Test @MainActor func queuedJumpCancelsOnDragSendAndScopeSwitchAndDrainsOnFingerUp() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        let chat = makeLongChat()
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)

        // Newer local send clears queued jump.
        controller.isApplyingSnapshot = true
        controller.requestJumpToBottom()
        #expect(controller.pendingJump != nil)
        let sendIntent = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "d-win", userPresentationID: "local:d-win:user"
        )
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, intent: sendIntent))
        #expect(controller.pendingJump == nil && controller.queuedSendIntent?.intent.attemptID == sendIntent.attemptID)
        controller.cancelQueuedSendIntent()

        // Cross-scope switch clears queued jump.
        controller.requestJumpToBottom()
        #expect(controller.pendingJump?.scopeKey == "c1::s1")
        controller.isApplyingSnapshot = false
        var otherChat = Chat(messages: [ChatMessage(role: "user", id: "o1", content: [.text("Other")])])
        otherChat.hasCompletedInitialLoad = true
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s2", state: state, chat: otherChat))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.pendingJump == nil && controller.lastScopeKey == "c1::s2")

        // Finger-up in scrollViewDidEndDragging drains a pending jump.
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)
        listView.setContentOffset(CGPoint(x: 0, y: -listView.adjustedContentInset.top), animated: false)
        controller.scrollViewWillBeginDragging(listView)
        controller.pendingJump = ChatTranscriptViewController.PendingJump(
            scopeKey: "c1::s1", interactionGeneration: controller.scrollState.userInteractionGeneration
        )
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        try await TranscriptTestHost.awaitSettled(controller)
        let viewport = controller.currentViewport(listView)
        #expect(abs(listView.contentOffset.y - viewport.targetOffsetForRealBottom) <= 1.5)
    }

    @Test @MainActor func tallComposerSendHidesReturnButtonImmediatelyWithoutStranding() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let button = controller.returnButton

        var chat = makeLongChat(count: 10)
        controller.apply(
            TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 148, reduceMotion: false))
        try await TranscriptTestHost.awaitSettled(controller)

        host.drag(to: -listView.adjustedContentInset.top)
        controller.view.layoutIfNeeded()
        #expect(!button.isHidden)
        let tallSafeBottom = controller.view.safeAreaLayoutGuide.layoutFrame.maxY - 12
        #expect(abs(button.frame.maxY - tallSafeBottom) <= 1.0)

        let turn = LocalUserTurn(draftID: "d-tall", text: "Sent from tall draft", imagePreviews: [])
        chat.upsertLocalTurn(turn)
        let intent = TranscriptTestHost.makeSendIntent(turn)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 60, intent: intent, reduceMotion: false
            ))
        // Must hide immediately upon registering the send intent, before snapshot completion.
        #expect(controller.isApplyingSnapshot && button.isHidden && button.alpha == 0)
        #expect(!controller.scrollState.showReturnButton && !button.accessibilityActivate())
        try await TranscriptTestHost.awaitSettled(controller)
        controller.view.layoutIfNeeded()

        #expect(button.isHidden && button.alpha == 0 && !controller.scrollState.showReturnButton)
        let collapsedSafeBottom = controller.view.safeAreaLayoutGuide.layoutFrame.maxY - 12
        #expect(abs(button.frame.maxY - collapsedSafeBottom) <= 1.0 && collapsedSafeBottom > tallSafeBottom + 80)
    }

    @Test @MainActor func queuedSendHidesPillBeforeApplyAndRestoresOnStaleCancel() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let button = controller.returnButton

        let chat = makeLongChat()
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, reduceMotion: false))
        try await TranscriptTestHost.awaitSettled(controller)
        host.drag(to: -listView.adjustedContentInset.top)
        #expect(!button.isHidden && controller.scrollState.showReturnButton)

        // Missing row send intent hides immediately on scheduleApply, then restores pill when cancelled.
        let missingIntent = LocalSendIntent(
            sessionKey: "s1", attemptID: UUID(), draftID: "missing", userPresentationID: "local:missing:user"
        )
        controller.scheduleApply(
            TranscriptTestHost.makeConfig(state: state, chat: chat, intent: missingIntent, reduceMotion: false))
        #expect(button.isHidden && button.alpha == 0 && !controller.scrollState.showReturnButton)
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.queuedSendIntent == nil && !button.isHidden && controller.scrollState.showReturnButton)
    }

    @Test @MainActor func imagePasteTextViewPlaceholderSyncsAcrossEditsAndProgrammaticClear() {
        var draft = ""
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let representable = PasteableTextView(
            text: binding, acceptsEdits: true, maximumImages: 8,
            onPasteStart: { 0 }, onImages: { _, _, _, _ in }
        )
        let coordinator = representable.makeCoordinator()
        let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 260, height: 44))
        view.delegate = coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        representable.applyConfiguration(to: view)
        view.layoutIfNeeded()

        let placeholder = view.placeholderLabel
        #expect(placeholder.text == "Message" && placeholder.textColor == .secondaryLabel)
        #expect(placeholder.adjustsFontForContentSizeCategory && !placeholder.isUserInteractionEnabled)
        #expect(!placeholder.isAccessibilityElement && placeholder.font == view.font)
        #expect(
            !placeholder.isHidden && abs(placeholder.frame.minX - 10) <= 0.5 && abs(placeholder.frame.minY - 10) <= 0.5)

        // User typing hides placeholder.
        view.text = "Hello"
        coordinator.textViewDidChange(view)
        #expect(draft == "Hello" && placeholder.isHidden)

        // Programmatic clear (e.g. .accepted send) reveals placeholder immediately.
        draft = ""
        representable.applyConfiguration(to: view)
        #expect(view.text.isEmpty && !placeholder.isHidden)
    }

    @Test @MainActor func slowHalfPointDragsDisarmFollowArmAtBottomAndRatchetReserve() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = makeLongChat(count: 16)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.scrollState.isFollowingBottom)

        // 1. Slow pixel-sized upward drag (20 pt in <= 0.5 pt steps) disarms follow before release and keeps offset.
        let stepSize = 1.0 / max(2, listView.traitCollection.displayScale)
        let upSteps = Int((20.0 / stepSize).rounded())
        let startY = listView.contentOffset.y
        stepDrag(in: controller, listView: listView, steps: upSteps, stepDelta: -stepSize)
        #expect(!controller.scrollState.isFollowingBottom)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(!controller.scrollState.isFollowingBottom)
        #expect(abs(listView.contentOffset.y - (startY - CGFloat(upSteps) * stepSize)) <= 1.0)

        // 2. Slow downward drag in <= 0.5 pt increments to real bottom arms sticky follow.
        let returnDistance = controller.currentViewport(listView).targetOffsetForRealBottom - listView.contentOffset.y
        let downSteps = Int((returnDistance / stepSize).rounded(.up))
        stepDrag(in: controller, listView: listView, steps: downSteps, stepDelta: stepSize)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(controller.scrollState.isFollowingBottom)

        // 3. Slow upward drag inside an active Turn 2+ reserve ratchets bottomReserveInset down live before finger-up.
        let turn = LocalUserTurn(draftID: "d-slow-ratchet", text: "Slow drag reserve test", imagePreviews: [])
        chat.upsertLocalTurn(turn)
        controller.apply(
            TranscriptTestHost.makeConfig(state: state, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn)))
        try await TranscriptTestHost.awaitSettled(controller)
        let initialReserve = controller.bottomReserveInset
        #expect(initialReserve > 40)

        let ratchetSteps = Int((12.0 / stepSize).rounded())
        stepDrag(in: controller, listView: listView, steps: ratchetSteps, stepDelta: -stepSize)
        #expect(controller.bottomReserveInset < initialReserve - 8)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
    }

    @MainActor
    private func stepDrag(
        in controller: ChatTranscriptViewController, listView: UICollectionView, steps: Int, stepDelta: CGFloat
    ) {
        controller.scrollViewWillBeginDragging(listView)
        var currentY = listView.contentOffset.y
        for _ in 0..<steps {
            currentY += stepDelta
            listView.setContentOffset(CGPoint(x: 0, y: currentY), animated: false)
            controller.scrollViewDidScroll(listView)
        }
    }
}
