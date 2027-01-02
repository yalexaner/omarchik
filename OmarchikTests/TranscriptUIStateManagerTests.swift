import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct TranscriptUIStateManagerTests {
    @Test @MainActor func preservesDisclosuresAndBottomFollowAcrossBackReenter() async throws {
        let conn1 = UUID()
        let manager = ChatTranscriptUIStateManager(initialConnectionVersion: conn1)
        let scope = "\(conn1.uuidString)::s1"
        let sharedState = manager.uiState(for: "s1", connectionVersion: conn1)
        manager.markActive(sessionKey: "s1", connectionVersion: conn1)

        var chat = makeRichChat()
        var host = TranscriptTestHost.make(state: sharedState)
        host.apply(scope: scope, chat: chat)
        try await host.awaitFullySettled()
        let (userID, turnID) = (host.controller.lastItemIDs[2], host.controller.lastItemIDs[3])
        let toolKey = try #require(
            ChatTurnWorkKeys.toolKey(rowID: turnID, kind: .call, callID: "c1", name: "grep", fallback: "s1"))
        sharedState.toggleUserBubbleExpanded(rowID: userID)
        sharedState.toggleCompletedExpanded(turnID: turnID)
        sharedState.toggleToolExpanded(key: toolKey)
        #expect(host.controller.scrollState.isFollowingBottom)
        host.tearDown()
        #expect(sharedState.savedViewport == .bottom(following: true))

        chat.messages.append(
            ChatMessage(
                role: "assistant", id: "a3", content: [.text("Arrived while away")],
                runId: "r3", stopReason: "stop"))
        host = TranscriptTestHost.make(state: sharedState)
        host.apply(scope: scope, chat: chat)
        try await host.awaitFullySettled()
        let listView = try #require(host.controller.collectionView)
        #expect(sharedState.isUserBubbleExpanded(rowID: userID) && sharedState.isCompletedExpanded(turnID: turnID))
        #expect(sharedState.isToolExpanded(key: toolKey) && host.controller.scrollState.isFollowingBottom)
        #expect(host.controller.currentViewport(listView).distanceFromRealBottom <= 1.0)
        host.tearDown()
        manager.markInactive(sessionKey: "s1", connectionVersion: conn1, isIncognito: false)
    }

    @Test @MainActor func preservesUntouchedSendAnchorAndManuallyMovedTurnTwo() async throws {
        let conn1 = UUID()
        let manager = ChatTranscriptUIStateManager(initialConnectionVersion: conn1)
        let scope = "\(conn1.uuidString)::s-anchor"
        let sharedState = manager.uiState(for: "s-anchor", connectionVersion: conn1)
        var chat = makeRichChat()
        var host = TranscriptTestHost.make(state: sharedState)
        host.apply(scope: scope, chat: chat)
        try await host.awaitFullySettled()

        let turn2 = LocalUserTurn(draftID: "d-anchor", text: "Anchored send", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(
            scope: scope, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2, sessionKey: "s-anchor"))
        try await host.awaitFullySettled()
        #expect(host.controller.sendAnchor?.rowID == turn2.presentationID && host.controller.bottomReserveInset > 0)
        host.tearDown()
        #expect(sharedState.savedViewport == .untouchedSendAnchor(rowID: turn2.presentationID))

        host = TranscriptTestHost.make(state: sharedState)
        host.apply(scope: scope, chat: chat)
        try await host.awaitFullySettled()
        #expect(host.controller.sendAnchor?.rowID == turn2.presentationID && host.controller.bottomReserveInset > 0)
        #expect(!host.controller.scrollState.isFollowingBottom)
        let topOffset = try TranscriptTestHost.rowTopOffset(
            rowID: turn2.presentationID, scope: scope, in: host.controller)
        #expect(abs(topOffset - 12) <= 1.5)

        let movedList = try #require(host.controller.collectionView)
        let movedTarget = max(-movedList.adjustedContentInset.top, movedList.contentOffset.y - 180)
        host.drag(to: movedTarget)
        host.tearDown()
        if case .readingPosition(_, _, let following) = sharedState.savedViewport {
            #expect(!following)
        } else {
            Issue.record("Expected readingPosition for manually moved Turn 2+ anchor")
        }

        host = TranscriptTestHost.make(state: sharedState)
        host.apply(scope: scope, chat: chat)
        try await host.awaitFullySettled()
        #expect(host.controller.sendAnchor == nil && host.controller.bottomReserveInset == 0)
        #expect(!host.controller.scrollState.isFollowingBottom)
        host.tearDown()
    }

    @Test @MainActor func preservesParkedTurnOneSendWithoutSwitchingToFollow() async throws {
        let conn1 = UUID()
        let manager = ChatTranscriptUIStateManager(initialConnectionVersion: conn1)
        let state = manager.uiState(for: "s-turn1", connectionVersion: conn1)
        let scope = "\(conn1.uuidString)::s-turn1"
        let turn1 = LocalUserTurn(draftID: "d1", text: "Turn one parked", imagePreviews: [])
        var chat = Chat(hasCompletedInitialLoad: true)
        chat.upsertLocalTurn(turn1)

        var host = TranscriptTestHost.make(state: state)
        host.apply(scope: scope, chat: chat, intent: TranscriptTestHost.makeSendIntent(turn1, sessionKey: "s-turn1"))
        try await host.awaitFullySettled()
        #expect(host.controller.sendAnchor == nil && !host.controller.scrollState.isFollowingBottom)
        host.tearDown()

        let longReply = (1...36).map { "Reply line \($0) growing far beyond viewport." }.joined(separator: "\n")
        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Turn one parked")], idempotencyKey: "d1:user"),
            ChatMessage(role: "assistant", id: "a1", content: [.text(longReply)], runId: "r1", stopReason: "stop")
        ]
        chat.localTurns = []
        host = TranscriptTestHost.make(state: state)
        host.apply(scope: scope, chat: chat)
        try await host.awaitFullySettled()
        let listView = try #require(host.controller.collectionView)
        #expect(!host.controller.scrollState.isFollowingBottom)
        #expect(abs(listView.contentOffset.y - (-listView.adjustedContentInset.top)) <= 2.0)
        host.tearDown()
    }

    @Test @MainActor func enforcesWarmAndTotalLRUBoundsAndPurgesScopeResetAndIncognito() {
        let conn1 = UUID()
        let manager = ChatTranscriptUIStateManager(initialConnectionVersion: conn1)
        var states: [ChatTranscriptUIState] = []
        for idx in 0..<6 {
            let key = "lru-\(idx)"
            let state = manager.uiState(for: key, connectionVersion: conn1)
            _ = state.syncTimeline(
                scopeKey: "\(conn1.uuidString)::\(key)",
                chat: Chat(messages: [ChatMessage(role: "user", id: "u-\(idx)", content: [.text("Hi")])]),
                isConnected: true)
            state.toggleUserBubbleExpanded(rowID: "msg:u-\(idx)#1")
            state.savedViewport = .bottom(following: false)
            states.append(state)
        }
        #expect(!states[0].hasWarmCaches && !states[1].hasWarmCaches)
        #expect(states[0].isUserBubbleExpanded(rowID: "msg:u-0#1"))
        #expect(states[0].savedViewport == .bottom(following: false))
        #expect(states[2].hasWarmCaches && states[5].hasWarmCaches)

        for idx in 6..<36 { _ = manager.uiState(for: "lru-\(idx)", connectionVersion: conn1) }
        #expect(manager.trackedCount == ChatTranscriptUIStateManager.maxTotalStates)
        #expect(manager.existingUIState(for: "lru-0", connectionVersion: conn1) == nil)

        manager.recordIncognitoSessions(["lru-35"])
        #expect(manager.existingUIState(for: "lru-35", connectionVersion: conn1) == nil)
        let incognitoState = manager.uiState(for: "lru-35", connectionVersion: conn1, isIncognito: true)
        #expect(manager.existingUIState(for: "lru-35", connectionVersion: conn1) == nil)
        #expect(incognitoState.savedViewport == nil)

        manager.markActive(sessionKey: "lru-34", connectionVersion: conn1)
        manager.markInactive(sessionKey: "lru-34", connectionVersion: conn1, isIncognito: true)
        #expect(manager.existingUIState(for: "lru-34", connectionVersion: conn1) == nil)

        manager.resetConnectionScope(to: UUID())
        #expect(manager.trackedCount == 0)
    }

    @MainActor
    private func makeRichChat() -> Chat {
        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 12)
        let longPrompt = (1...12).map { "User line \($0) expandable." }.joined(separator: "\n")
        chat.messages += [
            ChatMessage(role: "user", id: "u2", content: [.text(longPrompt)]),
            ChatMessage(
                role: "assistant", id: "a2",
                content: [.tool(kind: .call, callID: "c1", name: "grep", detail: "detail"), .text("Done")],
                runId: "r2", stopReason: "stop")
        ]
        return chat
    }
}
