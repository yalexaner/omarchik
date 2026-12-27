import Foundation
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    @Test @MainActor func tallComposerCollapseAndHistoryEchoPreservesSendAnchorSynchronously() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 148))
        try await TranscriptTestHost.awaitSettled(controller)
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two prompt from tall composer", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 148,
                intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.sendAnchor == .init(rowID: turn2.presentationID, sendGeneration: 0))
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        // Simultaneous .accepted composer shrink (148 -> 60) + history echo + short reply prefights synchronously.
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text("Short reply.")], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 60))
        #expect(controller.lastComposerInset == 60 && controller.scheduledConfig == nil)
        try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true)

        let expected = try #require(controller.measuredSendTarget(rowID: turn2.presentationID, in: listView))
        #expect(controller.lastComposerInset == 60 && controller.sendAnchor?.rowID == turn2.presentationID)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
        #expect(abs(controller.bottomReserveInset - expected.neededReserve) <= 1.0)
        #expect(abs(listView.verticalScrollIndicatorInsets.bottom - 60) <= 0.5)
    }

    @Test @MainActor func boundsOnlyKeyboardShowHideRetainsDormantAnchorAndIndicators() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)
        host.openKeyboard()
        #expect(!listView.automaticallyAdjustsScrollIndicatorInsets)
        #expect(abs(listView.adjustedContentInset.bottom - 60) <= 0.5)

        // Turn 2 + short reply fills 334 pt keyboard-open bounds -> dormant zero-reserve anchor retained.
        let reply = (1...14).map { "Short reply line \($0) filling keyboard viewport." }.joined(separator: "\n")
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two zero deficit", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        chat.messages.append(
            ChatMessage(role: "assistant", id: "a2", content: [.text(reply)], runId: "d2", stopReason: "stop")
        )
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true)
        #expect(controller.bottomReserveInset == 0 && controller.sendAnchor?.rowID == turn2.presentationID)

        // Cancelled interactive hide pre-reserves synchronously then reconciles back to 0 keeping dormant anchor.
        host.postWillChange(from: 306, to: 0)
        #expect(controller.bottomReserveInset > 100 && listView.contentInset.bottom == controller.bottomReserveInset)
        #expect(abs(listView.verticalScrollIndicatorInsets.bottom - 60) <= 0.5)
        host.postWillChange(from: 140, to: 306)
        host.postDidChange(to: 306)
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.bottomReserveInset == 0 && controller.sendAnchor?.rowID == turn2.presentationID)

        // Full keyboard hide preserves offset without clamp, pins Turn 2 at 12 pt, and keeps indicator inset at 60.
        let offsetBeforeHide = listView.contentOffset.y
        host.postWillChange(from: 306, to: 0)
        #expect(controller.bottomReserveInset > 100)
        host.setHeight(700)
        #expect(abs(listView.contentOffset.y - offsetBeforeHide) <= 1.0)
        host.postDidChange(to: 0)
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.bottomReserveInset > 100 && listView.contentInset.bottom == controller.bottomReserveInset)
        #expect(abs(listView.verticalScrollIndicatorInsets.bottom - 60) <= 0.5)
        #expect(abs(controller.currentViewport(listView).composerOcclusion - 60) <= 0.5)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)
    }

    @Test(arguments: [false, true])
    @MainActor func pullDownDragDuringKeyboardHidePreservesDisplacementAcrossSnapshots(
        withStructuralSnapshot: Bool
    ) async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let controller = host.controller
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 14)
        host.apply(chat: chat)
        try await host.awaitFullySettled()
        host.openKeyboard()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two pull-down", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        let anchorOffset = listView.contentOffset.y
        #expect(anchorOffset > 140)

        // Pull down 120 pt into Turn 1 during a 306 pt keyboard hide -> zero clamp, no snap back.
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

        if withStructuralSnapshot {
            chat.messages.append(
                ChatMessage(role: "assistant", id: "a2", content: [.text("Short")], runId: "d2", stopReason: "stop"))
            host.apply(chat: chat)
            #expect(controller.isApplyingSnapshot)
        }

        host.postWillChange(from: 306, to: 0)
        #expect(controller.bottomReserveInset > 100 && listView.contentInset.bottom == controller.bottomReserveInset)
        host.setHeight(700)
        #expect(abs(listView.contentOffset.y - draggedOffset) <= 1.0)

        host.postDidChange(to: 0)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        try await host.awaitFullySettled()
        #expect(maxDrift <= 1.0 && abs(listView.contentOffset.y - draggedOffset) <= 1.0)
        #expect(listView.contentInset.bottom == controller.bottomReserveInset && controller.bottomReserveInset > 0)
        #expect(abs(listView.verticalScrollIndicatorInsets.bottom - 60) <= 0.5)
        #expect(controller.sendAnchor?.sendGeneration != controller.scrollState.userInteractionGeneration)

        // Scrolling back to realBottomOffset retires the remaining reserve completely.
        let realBottom = controller.currentViewport(listView).targetOffsetForRealBottom
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: 0, y: realBottom), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0 && controller.sendAnchor == nil)
    }

    @Test @MainActor func dynamicTypeRestingComposerReconcilesReserveAndRetiresOnManualScroll() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 148))
        try await TranscriptTestHost.awaitSettled(controller)

        let turn2 = LocalUserTurn(draftID: "d2", text: "Dynamic type turn", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 148,
                intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller)
        let reserveAtTall = controller.bottomReserveInset
        #expect(reserveAtTall > 0 && abs(listView.verticalScrollIndicatorInsets.bottom - 148) <= 0.5)

        // Shrinking to Dynamic Type resting height 88 synchronously increases reserve by ~60 pt and pins Turn 2.
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 88))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.bottomReserveInset >= reserveAtTall + 58)
        #expect(abs(listView.verticalScrollIndicatorInsets.bottom - 88) <= 0.5)
        #expect(abs((try TranscriptTestHost.rowTopOffset(rowID: turn2.presentationID, in: controller)) - 12) <= 1.0)

        // Settled long reply immediately reconciles reserve to 0 (dormant anchor); manual scroll retires anchor.
        let longBody = (1...36).map { "Long settled paragraph \($0) exceeding viewport." }.joined(separator: "\n\n")
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text(longBody)], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 88))
        try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        #expect(controller.sendAnchor?.rowID == turn2.presentationID)

        controller.scrollViewWillBeginDragging(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
        #expect(controller.sendAnchor == nil && controller.bottomReserveInset == 0)
    }

    @Test @MainActor func prependAndDecelerationFreezePreserveReserveInvariants() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two geometry checks", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller)
        let reserveAtSend = controller.bottomReserveInset
        #expect(reserveAtSend > 100)

        for idx in 0..<4 {
            chat.messages.insert(ChatMessage(role: "user", id: "old-\(idx)", content: [.text("Older \(idx)")]), at: 0)
        }
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(abs(controller.bottomReserveInset - reserveAtSend) <= 1.0 && controller.sendAnchor != nil)

        // Active deceleration freezes reserve reduction until deceleration ends on long reply.
        let longBody = (1...32).map { "Async measured paragraph \($0) with detail." }.joined(separator: "\n\n")
        controller.scrollViewWillBeginDragging(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(turn2.text)], idempotencyKey: "d2:user"),
            ChatMessage(role: "assistant", id: "a2", content: [.text(longBody)], runId: "d2", stopReason: "stop")
        ]
        chat.localTurns = []
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)
        let assistantID = try #require(controller.lastItemIDs.last)
        let markdown = state.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: assistantID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil { markdown.displayedSource == ChatMarkdownSource(text: longBody) }
        try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true)
        #expect(abs(controller.bottomReserveInset - reserveAtSend) <= 1.0)

        let safeOffset = controller.currentViewport(listView).targetOffsetForRealBottom - 40
        listView.setContentOffset(CGPoint(x: 0, y: safeOffset), animated: false)
        controller.scrollViewDidEndDecelerating(listView)
        #expect(controller.bottomReserveInset == 0 && controller.sendAnchor == nil)
        #expect(abs(listView.contentOffset.y - safeOffset) <= 0.5)
    }

    @Test @MainActor func rotationAndBouncePreserveReserveInvariants() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two rotation and bounce", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller)

        let applyOrientation: (CGRect) -> Void = { bounds in
            host.window?.frame = bounds
            host.container.view.frame = bounds
            controller.view.frame = bounds
            host.container.view.setNeedsLayout()
            host.container.view.layoutIfNeeded()
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            listView.layoutIfNeeded()
        }
        applyOrientation(CGRect(x: 0, y: 0, width: 700, height: 390))
        let landscapeExpected = try #require(controller.measuredSendTarget(rowID: turn2.presentationID, in: listView))
        #expect(abs((controller.keyboardState.restingBoundsHeight ?? 0) - 390) <= 1.0)
        #expect(abs(controller.bottomReserveInset - landscapeExpected.neededReserve) <= 1.0)

        applyOrientation(CGRect(x: 0, y: 0, width: 390, height: 700))
        let portraitExpected = try #require(controller.measuredSendTarget(rowID: turn2.presentationID, in: listView))
        #expect(abs(controller.bottomReserveInset - portraitExpected.neededReserve) <= 1.0)

        // Bounce overscroll past maximumOffsetY on a terminal turn never mints reserve above existingReserve.
        let existingReserve = controller.bottomReserveInset
        let maxBeforeBounce = controller.currentViewport(listView).maximumOffsetY
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: 0, y: maxBeforeBounce + 90), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: true)
        #expect(controller.bottomReserveInset <= existingReserve + 0.5)
        listView.setContentOffset(CGPoint(x: 0, y: maxBeforeBounce), animated: false)
        controller.scrollViewDidEndDecelerating(listView)
        #expect(controller.bottomReserveInset <= existingReserve + 0.5)
    }

    @Test @MainActor func scopeSwitchAndRemovedAnchorResetReserveSynchronously() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two rollback", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 148,
                intent: TranscriptTestHost.makeSendIntent(turn2)
            ))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.sendAnchor?.rowID == turn2.presentationID && controller.bottomReserveInset > 0)

        chat.removeLocalTurn(draftID: turn2.draftID)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat, composerInset: 60))
        #expect(
            controller.scheduledConfig == nil && controller.sendAnchor == nil
                && controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        try await TranscriptTestHost.awaitSettled(controller)

        let turn3 = LocalUserTurn(draftID: "d3", text: "Turn three before scope switch", imagePreviews: [])
        chat.upsertLocalTurn(turn3)
        controller.apply(
            TranscriptTestHost.makeConfig(
                state: state, chat: chat, composerInset: 148,
                intent: TranscriptTestHost.makeSendIntent(turn3)
            ))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.sendAnchor?.rowID == turn3.presentationID)
        let other = TranscriptTestHost.makeTwoTurnChat(lines: 6)
        controller.apply(
            TranscriptTestHost.makeConfig(scope: "c1::s2", state: state, chat: other, composerInset: 60))
        #expect(
            controller.scheduledConfig == nil && controller.lastScopeKey == "c1::s2" && controller.sendAnchor == nil)
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
    }
}
