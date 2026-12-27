import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TranscriptViewportAndImageStateTests {
    @Test func viewportReserveInsetExtendsMaxOffsetWithoutAlteringRealBottom() {
        // Short reply (realContentHeight = 300): reserve extends maximumOffsetY while distanceFromRealBottom stays 0.
        let shortReply = TranscriptViewport(
            offsetY: 0, boundsHeight: 874, topInset: 116, composerOcclusion: 94,
            contentHeight: 300, bottomReserveInset: 480
        )
        #expect(shortReply.realContentHeight == 300)
        #expect(shortReply.distanceFromRealBottom == 0)
        #expect(shortReply.targetOffsetForRealBottom == -116)
        #expect(shortReply.maximumOffsetY == 0)

        // Long reply scrolled into reserve: real bottom stays anchored to realContentHeight.
        let scrolledIntoReserve = TranscriptViewport(
            offsetY: 320, boundsHeight: 874, topInset: 116, composerOcclusion: 94,
            contentHeight: 1_000, bottomReserveInset: 480
        )
        #expect(scrolledIntoReserve.realContentHeight == 1_000)
        #expect(scrolledIntoReserve.unobscuredBottomY == 1_100)
        #expect(scrolledIntoReserve.distanceFromRealBottom == 0)
        #expect(scrolledIntoReserve.targetOffsetForRealBottom == 220)
        #expect(scrolledIntoReserve.maximumOffsetY == 700)

        // Scrolled above real bottom: distanceFromRealBottom is independent of bottomReserveInset.
        let aboveBottom = TranscriptViewport(
            offsetY: 120, boundsHeight: 874, topInset: 116, composerOcclusion: 94,
            contentHeight: 1_000, bottomReserveInset: 480
        )
        #expect(aboveBottom.distanceFromRealBottom == 100)
        #expect(
            TranscriptFooterGeometry.reserveInset(desiredUnobscuredBottomY: 780, realContentHeight: 300) == 480)
        #expect(
            TranscriptFooterGeometry.reserveInset(desiredUnobscuredBottomY: 780, realContentHeight: 1_000) == 0)
    }

    @MainActor
    @Test func multiImageOptimisticSendAndEchoNeverRetainsEmbeddedDataOnOrOffscreen() {
        let state = ChatTranscriptUIState()
        let (draftA, draftB) = (Data("RAW_IMAGE_A".utf8), Data("RAW_IMAGE_B".utf8))
        var chat = Chat()
        chat.upsertLocalTurn(LocalUserTurn(draftID: "d1", text: "Photos", imagePreviews: [draftA, draftB]))
        let rowID = state.syncTimeline(scopeKey: "c1::s1", chat: chat, isConnected: true)[0]
        let stripKey = ChatTranscriptUIState.scopedKey(rowID: rowID, child: "user")
        let embedded = [
            ChatImageAttachment(id: 0, content: .embedded(draftA)),
            ChatImageAttachment(id: 1, content: .embedded(draftB))
        ]
        let previews = state.imagePreviews(for: stripKey, images: embedded)
        #expect(previews.isEmpty && !state.hasImagePreviewEntry(for: stripKey))
        #expect(previews.preview(for: embedded[0]) == draftA)

        let echo = ChatMessage(
            role: "user", id: "u-echo",
            content: [.remoteImage("img-a"), .remoteImage("img-b"), .text("Photos")], idempotencyKey: "d1:user"
        )
        chat.messages = [echo]
        chat.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: nil)
        #expect(state.syncTimeline(scopeKey: "c1::s1", chat: chat, isConnected: true) == [rowID])
        #expect(!state.hasImagePreviewEntry(for: stripKey))
        if case .user(_, let echoed) = state.box(for: rowID)?.item {
            #expect(
                echoed.content.allSatisfy {
                    if case .image = $0 { return false }
                    return true
                })
        } else {
            Issue.record("Expected echoed user row")
        }
    }

    @MainActor
    @Test func standaloneToolBlocksWithEmptyCallIDUseDistinctKeysAndKeepNonEmptyKeyStable() throws {
        let key0 = try #require(
            ChatTurnWorkKeys.toolKey(rowID: "r1", kind: .result, callID: "", name: "read", fallback: "standalone-0")
        )
        let key1 = try #require(
            ChatTurnWorkKeys.toolKey(rowID: "r1", kind: .result, callID: "", name: "read", fallback: "standalone-1")
        )
        let stable0 = try #require(
            ChatTurnWorkKeys.toolKey(rowID: "r1", kind: .result, callID: "c1", name: "read", fallback: "standalone-0")
        )
        let stable1 = try #require(
            ChatTurnWorkKeys.toolKey(rowID: "r1", kind: .result, callID: "c1", name: "read", fallback: "standalone-1")
        )
        #expect(key0 != key1 && stable0 == stable1)
        #expect(
            ChatTurnWorkKeys.toolKey(rowID: "", kind: .result, callID: "c1", name: "read", fallback: "standalone-0")
                == nil
        )

        let msg = ChatMessage(
            role: "tool", id: "t-standalone",
            content: [
                .tool(kind: .result, callID: "", name: "read", detail: "Line A1\nLine A2\nLine A3"),
                .tool(kind: .result, callID: "", name: "read", detail: "Line B1\nLine B2\nLine B3")
            ]
        )
        let state = ChatTranscriptUIState()
        func height() -> CGFloat {
            UIHostingController(rootView: StandaloneMessageView(message: msg, rowID: "r1", uiState: state))
                .sizeThatFits(in: CGSize(width: 320, height: 600)).height
        }
        let collapsed = height()
        state.toggleToolExpanded(key: key0)
        let firstExpanded = height()
        state.toggleToolExpanded(key: key1)
        let bothExpanded = height()
        #expect(firstExpanded > collapsed && bothExpanded > firstExpanded)
    }

    @MainActor
    @Test func synchronousReserveSendJumpAndScopeSwitchDrainMainSnapshotsCleanly() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Turn one")]),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Reply one")], runId: "r1", stopReason: "stop")
        ]
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)

        // 1) beginLocalSendAnchor sets reserve synchronously without a spacer snapshot; same-scope updates keep anchor.
        let intent2 = TranscriptTestHost.makeSendIntent(turn2)
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: chat, intent: intent2))
        #expect(controller.bottomReserveInset > 0 && controller.sendAnchor?.rowID == turn2.presentationID)
        var sendingChat = chat
        sendingChat.sending = true
        controller.apply(
            TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: sendingChat, intent: intent2))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.bottomReserveInset > 0 && controller.sendAnchor?.rowID == turn2.presentationID)

        // 2) performJumpToBottom clears reserve synchronously and lands at targetOffsetForRealBottom.
        controller.requestJumpToBottom()
        try await TranscriptTestHost.awaitSettled(controller)
        let afterJump = controller.currentViewport(listView)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0 && controller.sendAnchor == nil)
        #expect(abs(listView.contentOffset.y - afterJump.targetOffsetForRealBottom) <= 1.0)

        // 3) Scope switch during an in-flight main-section snapshot drops stale scope and resets reserve cleanly.
        var expandedChat = chat
        expandedChat.messages.append(ChatMessage(role: "user", id: "u3", content: [.text("Trigger snapshot")]))
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: expandedChat))
        #expect(controller.isApplyingSnapshot)
        var otherChat = Chat()
        otherChat.hasCompletedInitialLoad = true
        otherChat.messages = [ChatMessage(role: "user", id: "o1", content: [.text("Other session")])]
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s2", state: state, chat: otherChat))
        #expect(controller.pendingConfig?.scopeKey == "c1::s2")
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.lastScopeKey == "c1::s2" && controller.bottomReserveInset == 0)
    }

    @MainActor
    @Test func cancelledSendDispatchTaskDoesNotClearReplacementOrProcessIntent() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)

        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = [ChatMessage(role: "user", id: "o1", content: [.text("Session")])]
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s2", state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)

        let orphanIntent = LocalSendIntent(
            sessionKey: "s2", attemptID: UUID(), draftID: "orphan", userPresentationID: "missing-row"
        )
        controller.queuedSendIntent = ChatTranscriptViewController.QueuedSendIntent(
            intent: orphanIntent, scopeKey: "c1::s2",
            interactionGeneration: controller.scrollState.userInteractionGeneration
        )
        controller.scheduleQueuedSendProcessing()
        let cancelledTask = try #require(controller.sendDispatchTask)
        cancelledTask.cancel()
        controller.sendDispatchTask = nil
        let replacementTask = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
        controller.sendDispatchTask = replacementTask
        await cancelledTask.value
        #expect(controller.sendDispatchTask != nil)
        #expect(controller.queuedSendIntent?.intent.attemptID == orphanIntent.attemptID)
        replacementTask.cancel()
        controller.sendDispatchTask = nil
        controller.queuedSendIntent = nil
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func markdownViewMountsLiveDeltaWithoutBranchUnmount() async throws {
        let uiState = ChatTranscriptUIState()
        let key = ChatTranscriptUIState.scopedKey(rowID: "row-live", child: "body")
        let presentation = uiState.markdownPresentation(for: key)
        let ctx = ChatMarkdownStreamContext(turnID: "turn-1", replaceRevision: 0, isLive: true)
        let host = UIHostingController(
            rootView: ChatMarkdownView(text: "Hello **wor", stateKey: key, uiState: uiState, streamContext: ctx)
        )
        let window = TranscriptTestHost.attachToWindow(host)
        defer {
            window?.isHidden = true
            window?.rootViewController = nil
            presentation.cancel()
        }

        // First live delta triggers .onAppear even when elements == nil && isLive == true.
        try await TranscriptTestHost.waitUntil { presentation.displayedSource != nil }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        // Branch switch (nil -> [ChatMarkdownElement]) must NOT fire unmount (flush timer survives & stays retained).
        try await TranscriptTestHost.waitUntil {
            presentation.displayedSource == ChatMarkdownSource(text: "Hello **wor")
        }
        for idx in 0..<60 {
            _ = uiState.markdownPresentation(for: "idle-\(idx)")
        }
        #expect(uiState.markdownPresentation(for: key) === presentation)
    }

    @MainActor
    @Test func animateRowResizeGuardsDetachedApplyingSnapshotAndTornDown() async throws {
        let state = ChatTranscriptUIState()
        let detached = ChatTranscriptViewController(uiState: state)
        detached.loadViewIfNeeded()
        defer { detached.teardown() }
        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = [ChatMessage(role: "user", id: "u1", content: [.text("Line 1\n2\n3\n4\n5")])]
        detached.apply(TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: chat, reduceMotion: false))
        try await TranscriptTestHost.awaitSettled(detached)
        let rowID = try #require(detached.lastItemIDs.first)
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: rowID)

        // Detached (window == nil): runs mutation directly with no batch update crash.
        #expect(detached.collectionView?.window == nil)
        detached.animateRowResize(rowID: cellID) { state.toggleUserBubbleExpanded(rowID: rowID) }
        #expect(state.isUserBubbleExpanded(rowID: rowID))

        // Attached, isApplyingSnapshot == true: runs mutation directly without conflicting batch update.
        let host = TranscriptTestHost.make(state: state)
        defer { host.tearDown() }
        let controller = host.controller
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: chat, reduceMotion: false))
        try await TranscriptTestHost.awaitSettled(controller)
        controller.isApplyingSnapshot = true
        controller.animateRowResize(rowID: cellID) { state.toggleUserBubbleExpanded(rowID: rowID) }
        controller.isApplyingSnapshot = false
        #expect(!state.isUserBubbleExpanded(rowID: rowID))

        // Torn down: runs mutation directly with no crash.
        controller.teardown()
        controller.animateRowResize(rowID: cellID) { state.toggleUserBubbleExpanded(rowID: rowID) }
        #expect(state.isUserBubbleExpanded(rowID: rowID))
    }

    @MainActor
    @Test func animateRowResizeAttachedPreservesScrollAndWiresOnSelectText() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        var selectedTexts: [String] = []
        let chat = makeMultiTurnChat(turns: 8)
        let applyConfig: (Bool) -> Void = { reduceMotion in
            controller.apply(
                TranscriptTestHost.makeConfig(
                    scope: "c1::s1", state: state, chat: chat, reduceMotion: reduceMotion,
                    onSelectText: { selectedTexts.append($0) }
                )
            )
        }
        applyConfig(true)
        try await TranscriptTestHost.awaitSettled(controller)
        listView.layoutIfNeeded()

        controller.onSelectText?("User bubble text")
        #expect(selectedTexts == ["User bubble text"])

        let viewport = controller.currentViewport(listView)
        let readingOffset = min(viewport.maximumOffsetY, viewport.minimumOffsetY + 80)
        listView.setContentOffset(CGPoint(x: 0, y: readingOffset), animated: false)
        listView.layoutIfNeeded()

        let visibleTurns = listView.indexPathsForVisibleItems.sorted().compactMap { path -> (IndexPath, String)? in
            if case .row(_, let id) = controller.dataSource?.itemIdentifier(for: path), id.hasPrefix("run:") {
                return (path, id)
            }
            return nil
        }
        let (turnPath, turnRowID) = try #require(visibleTurns.first)
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: turnRowID)
        #expect(listView.cellForItem(at: turnPath) != nil)
        let collapsedHeight = try #require(listView.layoutAttributesForItem(at: turnPath)?.frame.height)

        controller.animateRowResize(rowID: cellID) { state.toggleCompletedExpanded(turnID: turnRowID) }
        #expect(state.isCompletedExpanded(turnID: turnRowID))
        let expandedHeight = try #require(listView.layoutAttributesForItem(at: turnPath)?.frame.height)
        #expect(expandedHeight > collapsedHeight && abs(listView.contentOffset.y - readingOffset) <= 1.0)

        applyConfig(false)
        controller.animateRowResize(rowID: cellID) { state.toggleCompletedExpanded(turnID: turnRowID) }
        #expect(!state.isCompletedExpanded(turnID: turnRowID))
        let recollapsedHeight = try #require(listView.layoutAttributesForItem(at: turnPath)?.frame.height)
        #expect(recollapsedHeight < expandedHeight && abs(listView.contentOffset.y - readingOffset) <= 1.0)

        controller.teardown()
        #expect(controller.onSelectText == nil)
    }

    @MainActor
    @Test func rolledBackTurnTwoAfterIdleAlignmentClearsPhantomSpacer() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        var chat = makeMultiTurnChat(turns: 1)
        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn two", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        let intent2 = TranscriptTestHost.makeSendIntent(turn2)
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: chat, intent: intent2))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(controller.scrollState.operation == .idle)
        #expect(
            controller.bottomReserveInset > 0 && controller.sendAnchor?.rowID == turn2.presentationID
                && controller.sendAnchor?.sendGeneration == controller.scrollState.userInteractionGeneration
        )

        chat.removeLocalTurn(draftID: turn2.draftID)
        controller.apply(TranscriptTestHost.makeConfig(scope: "c1::s1", state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller)
        #expect(
            controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0 && controller.sendAnchor == nil)
        #expect(controller.dataSource?.snapshot().sectionIdentifiers == [.main])
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 1.0)
    }

    private func makeMultiTurnChat(turns: Int) -> Chat {
        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = (1...turns).flatMap { idx in
            [
                ChatMessage(role: "user", id: "u\(idx)", content: [.text("Prompt \(idx)\n2\n3\n4\n5\n6")]),
                ChatMessage(
                    role: "assistant", id: "t\(idx)",
                    content: [.tool(kind: .call, callID: "c\(idx)", name: "search", detail: "detail \(idx)")],
                    runId: "r\(idx)", stopReason: "toolUse"
                ),
                ChatMessage(
                    role: "assistant", id: "a\(idx)", content: [.text("Reply \(idx) with body text.")],
                    runId: "r\(idx)", recordTimestampMs: Double(idx * 2_000), stopReason: "stop"
                )
            ]
        }
        return chat
    }
}
