import Foundation
import Testing
import UIKit

@testable import Omarchik

struct TranscriptPerformanceTests {
    @Test func viewportDistanceFromRealBottomExcludesReserveAndMatchesUIKitInsets() {
        // Reproduces the v1.2 210 pt inset bug coordinates with UIKit bounds (874) and composer occlusion (94).
        let atBottom = TranscriptViewport(
            offsetY: 3_931, boundsHeight: 874, topInset: 116, composerOcclusion: 94,
            contentHeight: 4_711, bottomReserveInset: 0
        )
        #expect(atBottom.distanceFromRealBottom == 0)
        #expect(atBottom.targetOffsetForRealBottom == 3_931)
        #expect(atBottom.maximumOffsetY == 3_931)

        // Bottom reserve inset extends maximumOffsetY without affecting realContentHeight or distanceFromRealBottom.
        let withReserve = TranscriptViewport(
            offsetY: 3_931, boundsHeight: 874, topInset: 116, composerOcclusion: 94,
            contentHeight: 4_711, bottomReserveInset: 500
        )
        #expect(withReserve.realContentHeight == 4_711)
        #expect(withReserve.distanceFromRealBottom == 0)
        #expect(withReserve.targetOffsetForRealBottom == 3_931)
        #expect(withReserve.maximumOffsetY == 4_431)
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

    @Test func manualScrollAndStickyBottomFollowStateTransitions() {
        var state = TranscriptScrollState()
        let openGen = state.beginInitialOpen()
        #expect(openGen != nil && state.isFollowingBottom && state.beginInitialOpen() == nil)
        state.beginManualScroll()
        #expect(state.operation == .idle && !state.isFollowingBottom && state.hasCompletedInitialPositioning)
        #expect(state.beginInitialOpen() == nil)
        state.endManualScroll()

        let jumpGen = state.beginJumpToBottom()
        #expect(state.operation == .jumpToBottom(generation: jumpGen) && state.isFollowingBottom)
        state.completeJumpToBottom(generation: jumpGen)
        #expect(state.operation == .idle && state.isFollowingBottom)

        // Non-user upward offset decrease must preserve sticky follow.
        let above = TranscriptViewport(offsetY: 450, boundsHeight: 500, contentHeight: 1_000)
        state.observeScroll(previousOffsetY: 500, viewport: above, hasSendAnchor: false, isUserScroll: false)
        #expect(state.isFollowingBottom)

        // Upward drag disarms follow; 19 pt short hides pill without arming; <= 2 pt downward without reserve arms.
        state.beginManualScroll()
        state.observeScroll(previousOffsetY: 500, viewport: above, hasSendAnchor: false, isUserScroll: true)
        #expect(!state.isFollowingBottom)
        let nineteenShort = TranscriptViewport(offsetY: 481, boundsHeight: 500, contentHeight: 1_000)
        state.observeScroll(previousOffsetY: 450, viewport: nineteenShort, hasSendAnchor: false, isUserScroll: true)
        state.updateVisibility(viewport: nineteenShort, hasMessages: true)
        #expect(!state.showReturnButton && !state.isFollowingBottom)
        let atBottom = TranscriptViewport(offsetY: 499, boundsHeight: 500, contentHeight: 1_000)
        state.observeScroll(previousOffsetY: 481, viewport: atBottom, hasSendAnchor: false, isUserScroll: true)
        #expect(state.isFollowingBottom)
        state.endManualScroll()

        // Local send disarms follow and live reserve blocks re-arming.
        state.beginLocalSend(attemptID: UUID(), anchorRowID: "local:d1:user")
        #expect(!state.isFollowingBottom)
        state.resetForSession()
        #expect(!state.hasCompletedInitialPositioning && !state.isFollowingBottom && state.beginInitialOpen() != nil)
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
        func makeConfig(scope: String, chat: Chat) -> ChatTranscriptCollectionView {
            ChatTranscriptCollectionView(
                scopeKey: scope, chat: chat, isConnected: true,
                hasMeasuredComposerInset: true, composerInset: 60,
                pendingLocalSendIntent: nil, reduceMotion: true, uiState: state,
                loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {},
                onRefresh: {}, onConsumeLocalSendIntent: { _ in }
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
        controller.apply(makeConfig(scope: "c1::s1", chat: populated))
        controller.requestJumpToBottom()
        // Drag while snapshot is in flight invalidates the queued jump.
        if let listView = controller.collectionView { controller.scrollViewWillBeginDragging(listView) }
        while controller.isApplyingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        #expect(controller.scrollState.operation == .idle)

        controller.apply(makeConfig(scope: "c2::s1", chat: Chat()))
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
                pendingLocalSendIntent: nil, reduceMotion: true, uiState: state,
                loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {},
                onRefresh: {}, onConsumeLocalSendIntent: { _ in }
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

    @Test func footerGeometryComputesSendToTopTargetAndReserveInset() {
        // Turn 1 send at top of viewport resolves to minimumOffsetY (-topInset).
        let turn1Target = TranscriptFooterGeometry.sendToTopTargetOffset(anchorMinY: 12, topInset: 116)
        #expect(turn1Target == -116)

        // Turn 2+ send below prior turns computes exact trailing reserve inset for desiredUnobscuredBottomY.
        let turn2Target = TranscriptFooterGeometry.sendToTopTargetOffset(anchorMinY: 220, topInset: 116)
        #expect(turn2Target == 92)
        let desiredBottom = turn2Target + 874 - 94
        #expect(
            TranscriptFooterGeometry.reserveInset(desiredUnobscuredBottomY: desiredBottom, realContentHeight: 300)
                == 572)
        #expect(
            TranscriptFooterGeometry.reserveInset(desiredUnobscuredBottomY: desiredBottom, realContentHeight: 900)
                == 0)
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

    @Test func sixtyFiveAliasPairsKeepPartialAheadOfUntimestampedTailWithNoRetainedIDs() throws {
        let anonymous = ChatMessage(role: "assistant", id: "", content: [.text("Earlier anonymous row")])
        let anchor = ChatMessage(role: "user", id: "anchor", content: [.text("First")])
        var chat = pendingChat(after: [anonymous, anchor])
        recordSuccessors(65, in: &chat)
        let pending = try #require(chat.finishedReplies.first)
        #expect(pending.successorRunIDs.count == PendingReply.maxSuccessorRunIDs)
        #expect(pending.lostSuccessorIDs)
        let runs = ["confirmed-16", "confirmed-17", "confirmed-18"]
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
        var chat = pendingChat(after: [ChatMessage(role: "user", id: "original-anchor", content: [.text("First")])])
        recordSuccessors(65, in: &chat)
        let pending = try #require(chat.finishedReplies.first)
        #expect(pending.successorRunIDs.count == PendingReply.maxSuccessorRunIDs && pending.lostSuccessorIDs)
        #expect(pending.successorRunIDs.contains("confirmed-0") && pending.successorRunIDs.contains("confirmed-64"))
        let timeline = ChatTimelineBuilder.build(
            messages: [historyRow("confirmed-0"), historyRow("confirmed-64")], finishedReplies: chat.finishedReplies
        )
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
