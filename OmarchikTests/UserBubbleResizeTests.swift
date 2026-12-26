import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    @MainActor
    private func makeConfig(
        scope: String = "c1::s1", state: ChatTranscriptUIState, chat: Chat, reduceMotion: Bool = false
    ) -> ChatTranscriptCollectionView {
        ChatTranscriptCollectionView(
            scopeKey: scope, chat: chat, isConnected: true, hasMeasuredComposerInset: true, composerInset: 60,
            jumpToBottomNonce: 0, pendingLocalSendIntent: nil, reduceMotion: reduceMotion, uiState: state,
            loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {}, onRefresh: {},
            onConsumeLocalSendIntent: { _ in }, onReturnButtonVisibilityChange: { _ in }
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
    private func mount(
        _ messages: [ChatMessage], state: ChatTranscriptUIState,
        controller: ChatTranscriptViewController, reduceMotion: Bool = true
    ) async throws {
        var chat = Chat()
        chat.hasCompletedInitialLoad = true
        chat.messages = messages
        controller.apply(makeConfig(state: state, chat: chat, reduceMotion: reduceMotion))
        try await waitUntil {
            !controller.isApplyingSnapshot && controller.scrollState.operation == .idle
                && controller.pendingConfig == nil && controller.sendDispatchTask == nil
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func waitForRowHeight(
        _ listView: UICollectionView, at path: IndexPath, above threshold: CGFloat
    ) async throws -> CGFloat {
        try await waitUntil {
            listView.layoutIfNeeded()
            return (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > threshold
        }
        return try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
    }

    @MainActor
    private func simpleRequest(
        expanding: Bool, topOffset: CGFloat = 0, rowID: String, state: ChatTranscriptUIState,
        onComplete: @escaping @MainActor () -> Void = {}
    ) -> UserBubbleResizeRequest {
        UserBubbleResizeRequest(
            isExpanding: expanding, textBubbleTopOffset: topOffset,
            mutate: { _ in state.toggleUserBubbleExpanded(rowID: rowID) }, onComplete: onComplete
        )
    }

    private func userMsg(_ id: String, _ text: String) -> ChatMessage {
        ChatMessage(role: "user", id: id, content: [.text(text)])
    }

    private func assistantMsg(_ id: String, _ runId: String, _ text: String) -> ChatMessage {
        ChatMessage(role: "assistant", id: id, content: [.text(text)], runId: runId, stopReason: "stop")
    }

    private func longUserText(lines: Int) -> String {
        (1...lines).map { "Line \($0) of the user message." }.joined(separator: "\n")
    }

    private func paragraphs(_ prefix: String, count: Int) -> String {
        (0..<count).map { "\(prefix) block \($0) with enough trailing filler words to span multiple wrapped lines." }
            .joined(separator: "\n\n")
    }

    private func tinyPNGData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    @Test @MainActor func shortUnprobedMessageKeepsNaturalVisibleHeight() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        try await mount(
            [ChatMessage(role: "user", id: "u-short", content: [.text("Hi")])],
            state: state, controller: controller, reduceMotion: true
        )
        listView.layoutIfNeeded()
        let rowID = try #require(controller.lastItemIDs.first)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: rowID)))
        let height = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        #expect(height > 30 && height < 70)
    }

    @Test @MainActor func twentyTwoLineBubbleResizesOnFrameOneAndCompletesCleanly() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        try await mount(
            [userMsg("u1", "Turn one"), assistantMsg("a1", "r1", "Reply one"), userMsg("u2", longUserText(lines: 22))],
            state: state, controller: controller, reduceMotion: false
        )
        let rowID = try #require(controller.lastItemIDs.last)
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: rowID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let collapsedHeight = try await waitForRowHeight(listView, at: path, above: 85)
        #expect(collapsedHeight < 180)

        var toggle = UserBubbleToggleState()
        var doneCount = 0
        let runToggle: (Bool) -> Void = { expanding in
            let token = toggle.nextToken()
            controller.animateUserBubbleResize(
                rowID: cellID,
                request: UserBubbleResizeRequest(
                    isExpanding: expanding, textBubbleTopOffset: 0,
                    mutate: {
                        toggle.applyMutation(isExpanding: expanding, animated: $0, reduceMotion: false)
                        state.toggleUserBubbleExpanded(rowID: rowID)
                    },
                    onComplete: { if toggle.complete(token: token) { doneCount += 1 } }
                )
            )
        }
        runToggle(true)
        #expect((listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > collapsedHeight + 200)
        try await waitUntil { doneCount == 1 && !controller.isAnimatingExplicitResize(rowID: cellID) }
        let cell = try #require(listView.cellForItem(at: path))
        let minSubY = cell.contentView.subviews.map { $0.convert($0.bounds, to: cell.contentView).minY }.min() ?? 0
        #expect(cell.clipsToBounds && cell.contentView.clipsToBounds && minSubY >= -0.5)

        runToggle(false)
        let collapsedFrame1 = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        #expect(toggle.isCollapsing && abs(collapsedFrame1 - collapsedHeight) <= 2.0)
        try await waitUntil { doneCount == 2 && !controller.isAnimatingExplicitResize(rowID: cellID) }
        let settledHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        #expect(!toggle.isCollapsing && abs(settledHeight - collapsedHeight) <= 2.0)
    }

    @Test func toggleStateTokenMatchingAndResetBehavior() {
        var toggle = UserBubbleToggleState()
        let firstToken = toggle.nextToken()
        toggle.applyMutation(isExpanding: true, animated: true, reduceMotion: false)
        #expect(!toggle.isCollapsing)

        let secondToken = toggle.nextToken()
        toggle.applyMutation(isExpanding: false, animated: true, reduceMotion: false)
        #expect(toggle.isCollapsing && !toggle.complete(token: firstToken) && toggle.isCollapsing)

        let thirdToken = toggle.nextToken()
        toggle.applyMutation(isExpanding: true, animated: true, reduceMotion: false)
        #expect(!toggle.isCollapsing && !toggle.complete(token: secondToken))
        #expect(toggle.complete(token: thirdToken) && !toggle.isCollapsing)

        let fourthToken = toggle.nextToken()
        toggle.applyMutation(isExpanding: false, animated: true, reduceMotion: false)
        toggle.reset()
        #expect(!toggle.isCollapsing && !toggle.complete(token: fourthToken))

        let reduceToken = toggle.nextToken()
        toggle.applyMutation(isExpanding: false, animated: true, reduceMotion: true)
        #expect(!toggle.isCollapsing && toggle.complete(token: reduceToken))
    }

    @Test @MainActor func rapidReversalCancelsStaleTokensAndBalancesResizeCounts() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        try await mount(
            [ChatMessage(role: "user", id: "u1", content: [.text(longUserText(lines: 22))])],
            state: state, controller: controller, reduceMotion: false
        )
        let rowID = try #require(controller.lastItemIDs.first)
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: rowID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let collapsedHeight = try await waitForRowHeight(listView, at: path, above: 85)

        var toggle = UserBubbleToggleState()
        var completedTokens: [Int] = []
        for expanding in [true, false, true] {
            let token = toggle.nextToken()
            controller.animateUserBubbleResize(
                rowID: cellID,
                request: UserBubbleResizeRequest(
                    isExpanding: expanding, textBubbleTopOffset: 0,
                    mutate: {
                        toggle.applyMutation(isExpanding: expanding, animated: $0, reduceMotion: false)
                        state.toggleUserBubbleExpanded(rowID: rowID)
                    },
                    onComplete: { if toggle.complete(token: token) { completedTokens.append(token) } }
                )
            )
        }
        try await waitUntil { !controller.isAnimatingExplicitResize(rowID: cellID) }
        let finalHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        #expect(state.isUserBubbleExpanded(rowID: rowID) && !toggle.isCollapsing)
        #expect(completedTokens == [toggle.toggleToken] && finalHeight > collapsedHeight + 200)
    }

    @Test @MainActor func pillClearanceRevealOffTopRevealAndNoCollapseScroll() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        try await mount(
            [
                userMsg("u1", "Turn one"), assistantMsg("a1", "r1", paragraphs("Turn 1", count: 8)),
                userMsg("u2", longUserText(lines: 10)), assistantMsg("a2", "r2", paragraphs("Turn 2", count: 10))
            ],
            state: state, controller: controller, reduceMotion: true
        )
        let rowID = controller.lastItemIDs[2]
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: rowID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        _ = try await waitForRowHeight(listView, at: path, above: 85)
        let frameBefore = try #require(listView.layoutAttributesForItem(at: path)?.frame)
        let topInset = listView.adjustedContentInset.top
        let usable = listView.bounds.height - topInset - listView.adjustedContentInset.bottom
        listView.setContentOffset(
            CGPoint(x: 0, y: max(-topInset, frameBefore.maxY - usable * 0.78 - topInset)), animated: false
        )
        listView.layoutIfNeeded()
        controller.updateReturnButtonVisibility()
        controller.prependAnchor = ChatTranscriptViewController.PrependAnchor(
            rowID: rowID, relativeMinY: 0, interactionGeneration: controller.scrollState.userInteractionGeneration,
            snapshotGeneration: controller.snapshotGeneration
        )

        let offsetBefore = listView.contentOffset.y
        controller.animateUserBubbleResize(
            rowID: cellID, request: simpleRequest(expanding: true, rowID: rowID, state: state)
        )
        let expandedFrame = try #require(listView.layoutAttributesForItem(at: path)?.frame)
        let unobscured = controller.unobscuredRect(in: listView)
        #expect(controller.scrollState.showReturnButton && controller.prependAnchor == nil)
        #expect(listView.contentOffset.y > offsetBefore + 20 && expandedFrame.maxY <= unobscured.maxY - 68 + 1.5)

        let offsetBeforeCollapse = listView.contentOffset.y
        controller.animateUserBubbleResize(
            rowID: cellID, request: simpleRequest(expanding: false, rowID: rowID, state: state)
        )
        #expect(abs(listView.contentOffset.y - offsetBeforeCollapse) <= 1.0)

        let offTopOffset = frameBefore.minY + 40 - topInset
        listView.setContentOffset(CGPoint(x: 0, y: offTopOffset), animated: false)
        listView.layoutIfNeeded()
        controller.animateUserBubbleResize(
            rowID: cellID, request: simpleRequest(expanding: true, rowID: rowID, state: state)
        )
        let afterOffTop = controller.unobscuredRect(in: listView)
        let frameAfterOffTop = try #require(listView.layoutAttributesForItem(at: path)?.frame)
        #expect(listView.contentOffset.y < offTopOffset && abs(frameAfterOffTop.minY - (afterOffTop.minY + 12)) <= 1.5)
    }

    @Test @MainActor func tallImageStripAndOverOneScreenTopCapReveal() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)
        let png = tinyPNGData()

        try await mount(
            [
                userMsg("u1", "Lead"),
                assistantMsg("a1", "r1", paragraphs("Intro", count: 6)),
                ChatMessage(
                    role: "user", id: "u-img", content: [.image(png), .image(png), .text(longUserText(lines: 10))]
                ),
                userMsg("u-huge", longUserText(lines: 36)),
                assistantMsg("a2", "r2", paragraphs("Trail", count: 8))
            ],
            state: state, controller: controller, reduceMotion: true
        )
        let topInset = listView.adjustedContentInset.top
        let imgRowID = controller.lastItemIDs[2]
        let imgCellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: imgRowID)
        let imgPath = try #require(controller.dataSource?.indexPath(for: imgCellID))
        _ = try await waitForRowHeight(listView, at: imgPath, above: 220)
        let imgFrameBefore = try #require(listView.layoutAttributesForItem(at: imgPath)?.frame)
        listView.setContentOffset(CGPoint(x: 0, y: imgFrameBefore.minY + 110 - topInset), animated: false)
        listView.layoutIfNeeded()
        controller.animateUserBubbleResize(
            rowID: imgCellID, request: simpleRequest(expanding: true, topOffset: 144, rowID: imgRowID, state: state)
        )
        let imgAfter = try #require(listView.layoutAttributesForItem(at: imgPath)?.frame)
        let imgUnobscured = controller.unobscuredRect(in: listView)
        #expect(imgAfter.minY + 144 >= imgUnobscured.minY + 10 && imgAfter.maxY <= imgUnobscured.maxY - 68 + 1.5)

        let hugeRowID = controller.lastItemIDs[3]
        let hugeCellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: hugeRowID)
        let hugePath = try #require(controller.dataSource?.indexPath(for: hugeCellID))
        let hugeBefore = try #require(listView.layoutAttributesForItem(at: hugePath)?.frame)
        listView.setContentOffset(CGPoint(x: 0, y: hugeBefore.minY - 200 - topInset), animated: false)
        listView.layoutIfNeeded()
        controller.animateUserBubbleResize(
            rowID: hugeCellID, request: simpleRequest(expanding: true, rowID: hugeRowID, state: state)
        )
        let hugeAfter = try #require(listView.layoutAttributesForItem(at: hugePath)?.frame)
        let hugeUnobscured = controller.unobscuredRect(in: listView)
        #expect(hugeAfter.height > hugeUnobscured.height && abs(hugeAfter.minY - (hugeUnobscured.minY + 12)) <= 1.5)
    }

    @Test @MainActor func guardsAndDisclosureCompatibilityPreserved() async throws {
        let state = ChatTranscriptUIState()
        let detached = ChatTranscriptViewController(uiState: state)
        detached.loadViewIfNeeded()
        let messages = [
            ChatMessage(role: "user", id: "u1", content: [.text(longUserText(lines: 10))]),
            ChatMessage(
                role: "assistant", id: "a1", content: [.thinking("Work step"), .text("Final")],
                runId: "r1", stopReason: "stop"
            )
        ]
        try await mount(messages, state: state, controller: detached, reduceMotion: false)
        let userID = try #require(detached.lastItemIDs.first)
        let userCellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: userID)
        var sawAnimated = true
        var completed = false
        detached.animateUserBubbleResize(
            rowID: userCellID,
            request: UserBubbleResizeRequest(
                isExpanding: true, textBubbleTopOffset: 0,
                mutate: {
                    sawAnimated = $0
                    state.toggleUserBubbleExpanded(rowID: userID)
                },
                onComplete: { completed = true }
            )
        )
        #expect(!sawAnimated && completed && state.isUserBubbleExpanded(rowID: userID))

        let (controller, window) = makeController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)
        try await mount(messages, state: state, controller: controller, reduceMotion: true)
        let turnID = try #require(controller.lastItemIDs.last)
        let turnCellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: turnID)
        let turnPath = try #require(controller.dataSource?.indexPath(for: turnCellID))
        let offsetBefore = listView.contentOffset.y
        let heightBefore = try #require(listView.layoutAttributesForItem(at: turnPath)?.frame.height)
        controller.animateRowResize(rowID: turnCellID) { state.toggleCompletedExpanded(turnID: turnID) }
        let heightAfter = try #require(listView.layoutAttributesForItem(at: turnPath)?.frame.height)
        #expect(heightAfter > heightBefore && abs(listView.contentOffset.y - offsetBefore) <= 1.0)
    }
}
