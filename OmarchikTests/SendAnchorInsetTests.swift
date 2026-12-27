import Foundation
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    enum PullDownSnapshotMode: CaseIterable, Sendable {
        case none
        case structural
        case spacer
    }

    @Test @MainActor func tallComposerCollapseAndHistoryEchoPreservesSendAnchorWithoutDoubleAdding() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 148, resting: 60))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two prompt from tall composer", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 148, resting: 60,
                intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.spacerAnchor == .init(rowID: turn2.presentationID, sendGeneration: 0))
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        // Simultaneous .accepted composer shrink (148 -> 60) + history echo + short reply.
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text("Short reply.")], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 60, resting: 60))
        #expect(controller.lastComposerInset == 148 && controller.scheduledConfig != nil)
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)

        let expected = try #require(controller.measuredSendTarget(rowID: turn2.presentationID, in: listView))
        #expect(controller.lastComposerInset == 60 && controller.spacerAnchor?.rowID == turn2.presentationID)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
        #expect(abs(controller.footerSpacerHeight - expected.spacerHeight) <= 1.0)
    }

    @Test @MainActor func boundsOnlyKeyboardShowHideRetainsZeroDeficitAnchorAndHandlesCancelledHide() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, resting: 60))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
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
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, resting: 60, intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.footerSpacerHeight == 0 && controller.spacerAnchor?.rowID == turn2.presentationID)
        controller.clearSettledSpacerIfSafe()
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID)

        // Cancelled interactive hide pre-reserves then reconciles back to 0 while keeping spacerAnchor.
        host.postWillChange(from: 306, to: 0)
        #expect(controller.footerSpacerHeight > 100)
        host.postWillChange(from: 140, to: 306)
        host.postDidChange(to: 306)
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.footerSpacerHeight == 0 && controller.spacerAnchor?.rowID == turn2.presentationID)

        // Full keyboard hide preserves offset without clamp and pins Turn 2 at 12 pt.
        let offsetBeforeHide = listView.contentOffset.y
        host.postWillChange(from: 306, to: 0)
        #expect(controller.footerSpacerHeight > 100)
        host.setHeight(700)
        #expect(abs(listView.contentOffset.y - offsetBeforeHide) <= 1.0)
        host.postDidChange(to: 0)
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(abs(listView.adjustedContentInset.bottom - 60) <= 0.5 && controller.footerSpacerHeight > 100)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test(arguments: PullDownSnapshotMode.allCases)
    @MainActor func pullDownDragDuringKeyboardHidePreservesDisplacementAcrossSnapshotModes(
        mode: PullDownSnapshotMode
    ) async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 14)
        host.apply(chat: chat, resting: 60)
        try await host.awaitFullySettled()
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two pull-down", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(chat: chat, resting: 60, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        let anchorOffset = listView.contentOffset.y
        #expect(anchorOffset > 140)

        // Pull down 120 pt into Turn 1 during a 306 pt keyboard dismissal -> zero clamp, no snap back.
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

        switch mode {
        case .none: break
        case .structural:
            chat.messages.append(
                ChatMessage(role: "assistant", id: "a2", content: [.text("Short")], runId: "d2", stopReason: "stop"))
            host.apply(chat: chat, resting: 60)
            #expect(controller.isApplyingSnapshot)
        case .spacer:
            controller.applySpacerSnapshot(height: max(40, controller.footerSpacerHeight + 20))
            #expect(controller.isApplyingSnapshot)
        }

        host.postWillChange(from: 306, to: 0)
        if mode != .none { #expect(controller.keyboardState.temporaryBottomReserveInset > 100) }
        host.setHeight(700)
        #expect(abs(listView.contentOffset.y - draggedOffset) <= 1.0)

        host.postDidChange(to: 0)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        try await host.awaitFullySettled()
        #expect(maxDrift <= 1.0 && controller.keyboardState.temporaryBottomReserveInset == 0)
        #expect(listView.contentInset.bottom == 0 && abs(listView.contentOffset.y - draggedOffset) <= 1.0)
        #expect(controller.spacerAnchor?.sendGeneration != controller.scrollState.userInteractionGeneration)
    }

    @Test @MainActor func dynamicTypeRestingComposerAndUnknownKeyboardGateSpacerRetirement() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 148, resting: 88))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)

        let turn2 = LocalUserTurn(draftID: "d2", text: "Dynamic type turn", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 148, resting: 88,
                intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.footerSpacerHeight > 0)

        // Settled long reply while composer > resting (148 > 88) holds; resting 88 (> 72 pt) retires cleanly.
        let longBody = (1...36).map { "Long settled paragraph \($0) exceeding viewport." }.joined(separator: "\n\n")
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text(longBody)], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 148, resting: 88))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.footerSpacerHeight > 0 && controller.spacerAnchor != nil)

        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 88, resting: 88))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.footerSpacerHeight == 0 && controller.spacerAnchor == nil)

        // Unknown keyboard (window == nil) holds retirement until attached to a resting window.
        let detachedState = ChatTranscriptUIState()
        let detached = ChatTranscriptViewController(uiState: detachedState)
        detached.loadViewIfNeeded()
        detached.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        detached.view.layoutIfNeeded()
        defer { detached.teardown() }
        detached.apply(TranscriptTestHost.makeConfig(state: detachedState, chat: chat, composerInset: 88, resting: 88))
        try await TranscriptTestHost.awaitSettled(detached, includeSpacerReconcile: true)
        detached.spacerAnchor = .init(rowID: turn2.presentationID, sendGeneration: 0)
        detached.applySpacerSnapshot(height: 180)
        try await TranscriptTestHost.awaitSettled(detached, includeSpacerReconcile: true)
        detached.clearSettledSpacerIfSafe()
        #expect(detached.footerSpacerHeight == 180 && detached.spacerAnchor != nil)

        host.window?.rootViewController = detached
        detached.view.layoutIfNeeded()
        #expect(detached.view.window != nil)
        detached.clearSettledSpacerIfSafe()
        try await TranscriptTestHost.awaitSettled(detached, includeSpacerReconcile: true)
        #expect(detached.footerSpacerHeight == 0 && detached.spacerAnchor == nil)
    }

    @Test @MainActor func prependAsyncMeasurementAndDecelerationEndRetireSpacerSafely() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two for prepend", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, resting: 60, intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        let spacerAtSend = controller.footerSpacerHeight
        #expect(spacerAtSend > 0)

        // Prepend shifts anchor minY dynamically so short reply never falsely retires spacer.
        for idx in 0..<4 {
            chat.messages.insert(ChatMessage(role: "user", id: "old-\(idx)", content: [.text("Older \(idx)")]), at: 0)
        }
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, resting: 60))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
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
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, resting: 60))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        let assistantID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: assistantID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil { markdown.displayedSource == ChatMarkdownSource(text: longBody) }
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
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.footerSpacerHeight == 0 && controller.spacerAnchor == nil)
        #expect(abs(listView.contentOffset.y - safeOffset) <= 0.5)
    }

    @Test @MainActor func scopeSwitchAndRemovedAnchorSkipComposerShrinkPreflight() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two rollback", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 148, resting: 60,
                intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.spacerAnchor?.rowID == turn2.presentationID)

        // Removed anchor + composer shrink skips preflight and clears spacer cleanly.
        chat.removeLocalTurn(draftID: turn2.draftID)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 60, resting: 60))
        #expect(
            controller.scheduledConfig == nil && controller.spacerAnchor == nil && controller.footerSpacerHeight == 0)
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)

        // Scope switch + composer shrink skips preflight and resets cleanly.
        let turn3 = LocalUserTurn(draftID: "d3", text: "Turn three before scope switch", imagePreviews: [])
        chat.upsertLocalTurn(turn3)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 148, resting: 60,
                intent: TranscriptTestHost.makeSendIntent(turn3)
            ))
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.spacerAnchor?.rowID == turn3.presentationID)
        let other = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        controller.apply(
            TranscriptTestHost.makeConfig(scope: "c1::s2", state: state, chat: other, composerInset: 60, resting: 60))
        #expect(
            controller.scheduledConfig == nil && controller.lastScopeKey == "c1::s2" && controller.spacerAnchor == nil)
        try await TranscriptTestHost.awaitSettled(controller, includeSpacerReconcile: true)
        #expect(controller.footerSpacerHeight == 0)
    }
}
