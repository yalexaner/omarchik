import Foundation
import Testing
import UIKit

@testable import Omarchik

struct TranscriptPerformanceTests {
    @Test func viewportDistanceFromRealBottomExcludesFooterAndMatchesUIKitInsets() {
        // Reproduces the v1.2 210 pt inset bug coordinates with UIKit bounds (874) and adjusted bottom inset (94).
        let atBottom = TranscriptViewport(
            offsetY: 3_931, boundsHeight: 874, topInset: 116, bottomInset: 94,
            contentHeight: 4_711, footerSpacerHeight: 0
        )
        #expect(atBottom.distanceFromRealBottom == 0)
        #expect(atBottom.targetOffsetForRealBottom == 3_931)

        // Footer spacer height never counts toward distanceFromRealBottom.
        let withFooter = TranscriptViewport(
            offsetY: 3_931, boundsHeight: 874, topInset: 116, bottomInset: 94,
            contentHeight: 5_211, footerSpacerHeight: 500
        )
        #expect(withFooter.realContentEndY == 4_711)
        #expect(withFooter.distanceFromRealBottom == 0)
    }

    @Test func returnButtonHysteresisAndEmptyGuard() {
        var state = TranscriptScrollState()
        func vp(_ distance: CGFloat, contentHeight: CGFloat = 1_000) -> TranscriptViewport {
            TranscriptViewport(
                offsetY: 500 - distance, boundsHeight: 500, contentHeight: contentHeight
            )
        }
        state.updateVisibility(viewport: vp(100), hasMessages: false)
        #expect(!state.showReturnButton)
        state.updateVisibility(viewport: vp(48), hasMessages: true)
        #expect(!state.showReturnButton)
        state.updateVisibility(viewport: vp(49), hasMessages: true)
        #expect(state.showReturnButton)
        // Band (20, 48] retains previous visibility.
        state.updateVisibility(viewport: vp(30), hasMessages: true)
        #expect(state.showReturnButton)
        state.updateVisibility(viewport: vp(20), hasMessages: true)
        #expect(!state.showReturnButton)
        state.updateVisibility(viewport: vp(35), hasMessages: true)
        #expect(!state.showReturnButton)
    }

    @Test func manualScrollCancelsActiveOperationsAndNeverReArmsAutoFollow() {
        var state = TranscriptScrollState()
        let openGen = state.beginInitialOpen()
        #expect(openGen != nil)
        // Reentrant beginInitialOpen while active must return nil instead of restarting generation.
        #expect(state.beginInitialOpen() == nil)
        state.beginManualScroll()
        #expect(state.operation == .idle)
        #expect(state.hasCompletedInitialPositioning)
        #expect(state.beginInitialOpen() == nil)
        state.endManualScroll()

        let jumpGen = state.beginJumpToBottom()
        #expect(state.operation == .jumpToBottom(generation: jumpGen))
        state.beginManualScroll()
        #expect(state.operation == .idle)
        state.endManualScroll()
        // Reaching bottom hides pill without starting any follow operation.
        state.updateVisibility(
            viewport: TranscriptViewport(offsetY: 500, boundsHeight: 500, contentHeight: 1_000),
            hasMessages: true
        )
        #expect(!state.showReturnButton && state.operation == .idle)

        state.resetForSession()
        #expect(!state.hasCompletedInitialPositioning && state.beginInitialOpen() != nil)
    }

    @Test @MainActor func uiStateHoistsRowStateAndSkipsFullRebuildOnLiveDelta() {
        let state = ChatTranscriptUIState()
        var chat = Chat()
        chat.messages = [ChatMessage(role: "user", id: "u0", content: [.text("Prior")])]
        chat.run = StreamingReply(id: "r1")
        chat.run?.text = "Hello"
        let firstIDs = state.syncTimeline(scopeKey: "conn1::s1", chat: chat, isConnected: false)
        #expect(state.structuralBuildCount == 1)
        let priorID = firstIDs.first
        let rowID = firstIDs.last

        // Live delta + offline->online transition patches active row AND updates earlier row connectivity.
        chat.run?.text = "Hello world"
        let secondIDs = state.syncTimeline(scopeKey: "conn1::s1", chat: chat, isConnected: true)
        #expect(secondIDs == firstIDs)
        #expect(state.structuralBuildCount == 1)
        if let priorID { #expect(state.box(for: priorID)?.isConnected == true) }
        if let rowID, case .assistantTurn(let turn) = state.box(for: rowID)?.item {
            #expect(turn.liveState?.text == "Hello world")
        } else {
            Issue.record("Expected patched live assistantTurn")
        }

        // Semantic tool keys unify live and persisted tool calls when callID is non-empty, and isolate empty callIDs.
        let liveKey = ChatTurnWorkKeys.toolKey(rowID: "r1", kind: .call, callID: "c1", name: "bash", fallback: "live-0")
        let stepKey = ChatTurnWorkKeys.toolKey(rowID: "r1", kind: .call, callID: "c1", name: "bash", fallback: "step-0")
        #expect(liveKey != nil && liveKey == stepKey)
        let emptyA = ChatTurnWorkKeys.toolKey(rowID: "r1", kind: .call, callID: "", name: "bash", fallback: "step-0")
        let emptyB = ChatTurnWorkKeys.toolKey(rowID: "r1", kind: .call, callID: "", name: "bash", fallback: "step-1")
        #expect(emptyA != emptyB)

        // Removing rows prunes hoisted state.
        if let rowID { state.toggleCompletedExpanded(turnID: rowID) }
        chat.run = nil
        _ = state.syncTimeline(scopeKey: "conn1::s1", chat: chat, isConnected: true)
        #expect(state.structuralBuildCount == 2)
        if let rowID { #expect(!state.isCompletedExpanded(turnID: rowID)) }
    }

    @Test @MainActor func collectionControllerAppliesInitialEmptySnapshotAndReconfiguresOnScopeChange() async throws {
        let state = ChatTranscriptUIState()
        let controller = ChatTranscriptViewController(uiState: state)
        controller.loadViewIfNeeded()
        func makeConfig(scope: String, chat: Chat, jumpNonce: Int = 0) -> ChatTranscriptCollectionView {
            ChatTranscriptCollectionView(
                scopeKey: scope, chat: chat, isConnected: true,
                hasMeasuredComposerInset: true, composerInset: 60,
                jumpToBottomNonce: jumpNonce, pendingLocalSendIntent: nil, reduceMotion: true, uiState: state,
                loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {},
                onRefresh: {}, onConsumeLocalSendIntent: { _ in }, onReturnButtonVisibilityChange: { _ in }
            )
        }
        var loadingChat = Chat()
        loadingChat.loading = true
        controller.apply(makeConfig(scope: "c1::s1", chat: loadingChat))
        while controller.isApplyingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        #expect(controller.dataSource?.snapshot().itemIdentifiers == [.emptyState(scope: "c1::s1")])

        var populated = Chat()
        populated.messages = [ChatMessage(role: "user", id: "u1", content: [.text("Hi")])]
        populated.hasCompletedInitialLoad = true
        controller.apply(makeConfig(scope: "c1::s1", chat: populated, jumpNonce: 1))
        // Drag while snapshot is in flight invalidates the queued jump.
        if let listView = controller.collectionView { controller.scrollViewWillBeginDragging(listView) }
        while controller.isApplyingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        #expect(controller.scrollState.operation == .idle)

        controller.apply(makeConfig(scope: "c2::s1", chat: Chat(), jumpNonce: 1))
        while controller.isApplyingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        #expect(controller.dataSource?.snapshot().itemIdentifiers == [.emptyState(scope: "c2::s1")])
        controller.teardown()
    }

    @Test @MainActor func queuedUpdatesKeepBoxIdentityAndHeaderReconfigureKeepsAnchor() async throws {
        let state = ChatTranscriptUIState()
        let controller = ChatTranscriptViewController(uiState: state)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        controller.view.layoutIfNeeded()
        func makeConfig(chat: Chat) -> ChatTranscriptCollectionView {
            ChatTranscriptCollectionView(
                scopeKey: "c1::s1", chat: chat, isConnected: true,
                hasMeasuredComposerInset: true, composerInset: 60,
                jumpToBottomNonce: 0, pendingLocalSendIntent: nil, reduceMotion: true, uiState: state,
                loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {},
                onRefresh: {}, onConsumeLocalSendIntent: { _ in }, onReturnButtonVisibilityChange: { _ in }
            )
        }
        var chatA = Chat()
        chatA.messages = [ChatMessage(role: "user", id: "u1", content: [.text("Initial")])]
        chatA.olderPage = .tail
        chatA.loading = true
        chatA.hasCompletedInitialLoad = true
        controller.apply(makeConfig(chat: chatA))
        while controller.isApplyingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        let rowID = try #require(controller.lastItemIDs.first)
        let originalBox = try #require(state.box(for: rowID))

        // While a snapshot is in flight, queue empty then updated [u1]; box identity must survive.
        controller.isApplyingSnapshot = true
        controller.apply(makeConfig(chat: Chat()))
        var chatAUpdated = chatA
        chatAUpdated.messages = [ChatMessage(role: "user", id: "u1", content: [.text("Updated")])]
        controller.apply(makeConfig(chat: chatAUpdated))
        controller.isApplyingSnapshot = false
        controller.onSnapshotApplied()
        while controller.isApplyingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        let drainedBox = try #require(state.box(for: rowID))
        #expect(drainedBox === originalBox)
        if case .user(_, let msg) = drainedBox.item {
            #expect(msg.content == [.text("Updated")])
        } else {
            Issue.record("Expected updated user row in retained box")
        }

        // Loading-only header reconfigure after prepend must keep snapshotGeneration and prependAnchor alive.
        controller.prependAnchor = ChatTranscriptViewController.PrependAnchor(
            rowID: rowID, relativeMinY: 40,
            interactionGeneration: controller.scrollState.userInteractionGeneration,
            snapshotGeneration: controller.snapshotGeneration
        )
        let genBefore = controller.snapshotGeneration
        chatAUpdated.loading = false
        controller.apply(makeConfig(chat: chatAUpdated))
        while controller.isApplyingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        #expect(controller.snapshotGeneration == genBefore)
        #expect(controller.prependAnchor?.rowID == rowID)
        controller.teardown()
    }

    @Test func footerGeometryHandlesSendToTopShrinkSafeFloorAndProgressiveRetirement() {
        // Short first send at top of viewport.
        let target = TranscriptFooterGeometry.sendToTopTargetOffset(anchorMinY: 12, topInset: 116)
        #expect(target == -116)
        let desiredBottom = target + 874 - 94
        #expect(
            TranscriptFooterGeometry.spacerHeight(desiredUnobscuredBottomY: desiredBottom, realContentEndY: 100) == 564)
        // Streaming grows 1:1, short final holds remaining spacer.
        #expect(
            TranscriptFooterGeometry.spacerHeight(desiredUnobscuredBottomY: desiredBottom, realContentEndY: 220) == 444)

        // Zero-spacer shrink with already-clamped offset: preserved 220 (bottom 1000), realEnd 1100 -> 900,
        // UIKit clamped offset to 120 => grows 100 pt spacer from 0 and restores offset 220.
        let zeroSpacerShrunk = TranscriptViewport(
            offsetY: 120, boundsHeight: 874, topInset: 116, bottomInset: 94,
            contentHeight: 900, footerSpacerHeight: 0
        )
        let zeroAdj = TranscriptFooterGeometry.shrinkSafeAdjustment(
            preservedOffsetY: 220, viewport: zeroSpacerShrunk
        )
        #expect(zeroAdj.spacerHeight == 100)
        #expect(zeroAdj.restoredOffsetY == 220)

        // Existing-spacer shrink: unobscured bottom 1000, realEnd shrinks 700 -> 600 => spacer grows 300 -> 400.
        let shrunkVP = TranscriptViewport(
            offsetY: 220, boundsHeight: 874, topInset: 116, bottomInset: 94,
            contentHeight: 900, footerSpacerHeight: 300
        )
        let adj = TranscriptFooterGeometry.shrinkSafeAdjustment(preservedOffsetY: 220, viewport: shrunkVP)
        #expect(adj.spacerHeight == 400)

        // Progressive retirement on deliberate upward scroll toward history (offsetY drops 220 -> 70).
        let scrolledUp = TranscriptViewport(
            offsetY: 70, boundsHeight: 874, topInset: 116, bottomInset: 94,
            contentHeight: 1_000, footerSpacerHeight: 300
        )
        #expect(TranscriptFooterGeometry.retiredSpacerOnScroll(viewport: scrolledUp) == 150)

        // Scrolling further up retires spacer to 0; downward bounce past max never grows spacer.
        let farUp = TranscriptViewport(
            offsetY: -100, boundsHeight: 874, topInset: 116, bottomInset: 94,
            contentHeight: 850, footerSpacerHeight: 150
        )
        #expect(TranscriptFooterGeometry.retiredSpacerOnScroll(viewport: farUp) == 0)
        let bounced = TranscriptViewport(
            offsetY: 400, boundsHeight: 874, topInset: 116, bottomInset: 94,
            contentHeight: 1_000, footerSpacerHeight: 300
        )
        #expect(TranscriptFooterGeometry.retiredSpacerOnScroll(viewport: bounced) == 300)
    }

    @Test(arguments: [false, true])
    func gapFromThirtyThreeAliasPairsKeepsPartialAfterOlderHistoryAndBeforeEvictedSuccessors(reset: Bool) throws {
        let older = historyRow("older-history")
        var chat = pendingChat(after: [older, ChatMessage(role: "user", id: "anchor", content: [.text("First")])])
        recordSuccessors(33, in: &chat)
        let pending = try #require(chat.finishedReplies.first)
        #expect(!pending.successorRunIDs.contains("confirmed-16"))
        #expect(pending.lostSuccessorIDs)
        try replaceTail([older, historyRow("confirmed-16"), historyRow("confirmed-17")], in: &chat, reset: reset)
        #expect(orderedRuns(chat) == ["older-history", "partial", "confirmed-16", "confirmed-17"])
    }

    @Test func sixtyFiveAliasPairsPlacePartialBeforeAnEvictedRunAndAKnownSuccessor() throws {
        let anchor = ChatMessage(role: "user", id: "anchor", content: [.text("First")], timestamp: 200)
        var chat = pendingChat(after: [anchor])
        recordSuccessors(65, in: &chat)
        let pending = try #require(chat.finishedReplies.first)
        #expect(!pending.successorRunIDs.contains("confirmed-16"))
        #expect(pending.successorRunIDs.contains("confirmed-64"))
        try replaceTail(
            [historyRow("prior", time: 100), historyRow("confirmed-16", time: 200), historyRow("confirmed-64")],
            in: &chat
        )
        #expect(orderedRuns(chat) == ["prior", "partial", "confirmed-16", "confirmed-64"])
        try replaceTail([historyRow("confirmed-16"), historyRow("confirmed-17")], in: &chat)
        #expect(orderedRuns(chat) == ["partial", "confirmed-16", "confirmed-17"])
    }

    @Test func thousandAliasPairsKeepPartialAheadOfUntimestampedTailWithNoRetainedIDs() throws {
        let anonymous = ChatMessage(role: "assistant", id: "", content: [.text("Earlier anonymous row")])
        let anchor = ChatMessage(role: "user", id: "anchor", content: [.text("First")])
        var chat = pendingChat(after: [anonymous, anchor])
        recordSuccessors(1_000, in: &chat)
        let pending = try #require(chat.finishedReplies.first)
        #expect(pending.successorRunIDs.count == PendingReply.maxSuccessorRunIDs)
        #expect(pending.lostSuccessorIDs)
        let runs = ["confirmed-16", "confirmed-17", "confirmed-500"]
        #expect(pending.successorRunIDs.allSatisfy { !runs.contains($0) })
        let first = ChatMessage(
            role: "assistant", id: "", content: [.text("Later anonymous row")], runId: runs[0], stopReason: "stop"
        )
        try replaceTail([first] + runs.dropFirst().map { historyRow($0) }, in: &chat)
        #expect(orderedRuns(chat) == ["partial"] + runs)
    }

    private func pendingChat(after messages: [ChatMessage]) -> Chat {
        var chat = Chat(messages: messages)
        var partial = StreamingReply(id: "partial")
        partial.text = "Partial answer"
        partial.endState = .aborted
        chat.recordFinishedReply(partial)
        return chat
    }

    private func recordSuccessors(_ count: Int, in chat: inout Chat) {
        for index in 0..<count {
            chat.recordSuccessorRun("logical-\(index)")
            chat.recordSuccessorAlias("confirmed-\(index)", for: "logical-\(index)")
        }
    }

    private func replaceTail(_ rows: [ChatMessage], in chat: inout Chat, reset: Bool = true) throws {
        let envelope = Data(#"{"windowReset":\#(reset)}"#.utf8)
        let history = try JSONDecoder().decode(ChatHistory.self, from: envelope)
        chat.replaceTail(with: rows, from: history)
    }

    private func historyRow(_ run: String, time: Double? = nil) -> ChatMessage {
        ChatMessage(
            role: "assistant", id: "row-\(run)", content: [.text(run)], runId: run,
            recordTimestampMs: time, stopReason: "stop"
        )
    }

    private func orderedRuns(_ chat: Chat) -> [String] {
        ChatTimelineBuilder.build(messages: chat.messages, finishedReplies: chat.finishedReplies).compactMap {
            if case .assistantTurn(let turn) = $0 { return turn.runId }
            return nil
        }
    }

    @Test func evictedSuccessorsStillAnchorPartialBeforeEarliestRecognizedRun() throws {
        var chat = Chat()
        var partial = StreamingReply(id: "partial")
        partial.text = "Partial answer"
        partial.endState = .aborted
        chat.messages = [ChatMessage(role: "user", id: "original-anchor", content: [.text("First")])]
        chat.recordFinishedReply(partial)
        for index in 0..<90 {
            chat.recordSuccessorRun("logical-\(index)")
            chat.recordSuccessorAlias("confirmed-\(index)", for: "logical-\(index)")
        }
        let pending = try #require(chat.finishedReplies.first)
        #expect(pending.successorRunIDs.count == PendingReply.maxSuccessorRunIDs)
        #expect(pending.lostSuccessorIDs)
        #expect(pending.successorRunIDs.contains("confirmed-0"))
        #expect(pending.successorRunIDs.contains("confirmed-89"))
        let history = [
            ChatMessage(
                role: "assistant", content: [.text("First successor")], runId: "confirmed-0", stopReason: "stop"),
            ChatMessage(role: "assistant", content: [.text("Latest")], runId: "confirmed-89", stopReason: "stop")
        ]
        let timeline = ChatTimelineBuilder.build(messages: history, finishedReplies: chat.finishedReplies)
        let first = try #require(timeline.first)
        if case .assistantTurn(let turn) = first {
            #expect(turn.liveState?.text == "Partial answer")
        } else {
            Issue.record("Expected the unmatched partial before retained successor rows")
        }
    }

    @Test func replacementDeltaClearsPreviousStepActivity() throws {
        let delta = try JSONDecoder().decode(
            ChatEvent.self,
            from: Data(
                #"{"sessionKey":"s","runId":"r","seq":2,"state":"delta","replace":true,"deltaText":"Next"}"#.utf8)
        )
        var run = StreamingReply(id: "r")
        run.text = "Previous"
        run.activityBlocks = [.thinking("Previous step")]
        run.apply(delta)
        #expect(run.text == "Next")
        #expect(run.activityBlocks.isEmpty)
    }

    @MainActor
    @Test func decodedThumbnailsAreReusedAtTheSameSize() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40))
        let data = renderer.pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        let cache = ChatThumbnailCache()
        let first = try #require(await cache.image(data, pixels: 24))
        let second = try #require(await cache.image(Data(data), pixels: 24))
        let smaller = try #require(await cache.image(data, pixels: 8))
        #expect(first === second)
        #expect(first !== smaller)
        #expect(first.width == 24 && smaller.width == 8)
    }

    @MainActor
    @Test func mountedImagePreviewsSurviveLRUEvictionUntilReleased() {
        let state = ChatTranscriptUIState()
        var chat = Chat()
        chat.messages = [ChatMessage(role: "user", id: "u0", content: [.remoteImage("media://m0")])]
        let rowID = state.syncTimeline(scopeKey: "c1::s1", chat: chat, isConnected: true)[0]
        let key = ChatTranscriptUIState.scopedKey(rowID: rowID, child: "img")
        let remote = [ChatImageAttachment(id: 0, content: .remote(source: "media://m0", messageID: "u0"))]
        let payload = Data("PREVIEW_BYTES".utf8)

        state.retainImagePreviews(for: key)
        state.storeImagePreview(payload, for: remote[0], key: key, images: remote)
        for idx in 0..<60 {
            let other = [ChatImageAttachment(id: 0, content: .remote(source: "media://o\(idx)", messageID: "m\(idx)"))]
            _ = state.imagePreviews(for: "idle-\(idx)", images: other)
        }
        #expect(state.hasImagePreviewEntry(for: key))
        #expect(state.imagePreviews(for: key, images: remote).preview(for: remote[0]) == payload)

        state.releaseImagePreviews(for: key)
        for idx in 60..<110 {
            let other = [ChatImageAttachment(id: 0, content: .remote(source: "media://o\(idx)", messageID: "m\(idx)"))]
            _ = state.imagePreviews(for: "idle-\(idx)", images: other)
        }
        #expect(!state.hasImagePreviewEntry(for: key))
    }
}
