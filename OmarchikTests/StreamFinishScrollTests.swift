import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    @MainActor
    private struct StreamFinishFixture {
        var chat: Chat
        var run: StreamingReply
        let turnID: String
        let path: IndexPath
        let markdown: ChatMarkdownPresentation
        let liveHeight: CGFloat
    }

    @MainActor
    private final class OffsetJumpTracker {
        private let expectedOffset: CGFloat
        private weak var listView: UICollectionView?
        private var token: NSKeyValueObservation?
        private(set) var maxUnexpectedJump: CGFloat = 0

        init(listView: UICollectionView, expectedOffset: CGFloat) {
            self.expectedOffset = expectedOffset
            self.listView = listView
            token = listView.observe(\.contentOffset, options: [.new]) { [weak self] _, change in
                let offsetY = change.newValue?.y
                MainActor.assumeIsolated { self?.sample(offsetY: offsetY) }
            }
        }

        func sample(_ scrollView: UIScrollView? = nil, offsetY: CGFloat? = nil) {
            guard let scrollView = scrollView ?? listView else { return }
            let minOffset = -scrollView.adjustedContentInset.top
            let maxOffset = max(
                minOffset,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            )
            let currentY = offsetY ?? scrollView.contentOffset.y
            maxUnexpectedJump = max(maxUnexpectedJump, abs(currentY - min(expectedOffset, maxOffset)))
        }

        func stop() { token?.invalidate() }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func turnTwoBottomScrolledStreamFinishAndCoalescedStepRender() async throws {
        let state = ChatTranscriptUIState()
        let host = try makeReviewHost(state: state)
        defer { host.tearDown() }
        let (controller, listView) = (host.controller, try #require(host.controller.collectionView))
        let preambles = (1...4).map { "Tool preamble \($0) explaining intermediate step." }
        let line = "with detailed multi-line analysis and enough trailing words to wrap cleanly."
        let baseBody = (0..<24).map { "Final **paragraph \($0)** \(line)" }.joined(separator: "\n\n")
        let liveBody = baseBody + "\n\nTrailing live"
        let pendingBody = liveBody + "\n\nPending summary paragraph extending visible layout height."
        let committedBody = pendingBody + "\n\nCommitted summary paragraph extending visible layout height."

        var fixture = try await mountTurnTwoStream(
            state: state, controller: controller, listView: listView, preambles: preambles, liveBody: liveBody
        )
        let expectedOffset = scrollNearBottomAndAssertStraddling(listView: listView, path: fixture.path)
        let tracker = OffsetJumpTracker(listView: listView, expectedOffset: expectedOffset)
        defer { tracker.stop() }

        let overlayFinal = ChatMessage(
            role: "assistant", id: "a2", content: [.text((preambles + [pendingBody]).joined(separator: "\n\n"))],
            runId: "r2", recordTimestampMs: 93_000, stopReason: "stop"
        )
        fixture.run.apply(reviewFinal("r2", seq: 50, message: overlayFinal))
        fixture.chat.run = nil
        fixture.chat.recordFinishedReply(fixture.run)
        controller.apply(reviewConfig(state: state, chat: fixture.chat))
        let pendingHeight = try await waitForSettledVisibleRowLayout(
            controller, listView: listView, fixture: fixture, text: pendingBody, minimumHeight: fixture.liveHeight + 10
        )
        tracker.sample(listView)
        #expect(tracker.maxUnexpectedJump <= 2 && !fixture.markdown.elements.isEmpty)
        if case .assistantTurn(let pendingTurn) = state.box(for: fixture.turnID)?.item {
            #expect(pendingTurn.summaryLabel == "Worked for 1m 23s" && pendingTurn.workSteps.count == 4)
        }

        let work = ChatMessage(
            role: "assistant", id: "w2",
            content: [.text(preambles[0]), .tool(kind: .call, callID: "c1", name: "grep", detail: "q")],
            runId: "r2", stopReason: "toolUse"
        )
        let finalRow = ChatMessage(
            role: "assistant", id: "a2", content: [.text(committedBody)],
            runId: "r2", recordTimestampMs: 93_000, stopReason: "stop"
        )
        fixture.chat.messages += [work, finalRow]
        fixture.chat.reconcileFinishedReplies()
        controller.apply(reviewConfig(state: state, chat: fixture.chat))
        _ = try await waitForSettledVisibleRowLayout(
            controller, listView: listView, fixture: fixture, text: committedBody, minimumHeight: pendingHeight + 10
        )
        tracker.sample(listView)
        #expect(tracker.maxUnexpectedJump <= 2 && !fixture.markdown.elements.isEmpty)
    }

    @MainActor
    private func scrollNearBottomAndAssertStraddling(listView: UICollectionView, path: IndexPath) -> CGFloat {
        let maxY = listView.contentSize.height - listView.bounds.height + listView.adjustedContentInset.bottom
        listView.setContentOffset(CGPoint(x: 0, y: max(200, maxY - 24)), animated: false)
        listView.layoutIfNeeded()
        let expectedOffset = listView.contentOffset.y
        let frame = listView.layoutAttributesForItem(at: path)?.frame ?? .zero
        let topY = expectedOffset + listView.adjustedContentInset.top
        #expect(expectedOffset >= 200 && frame.minY < topY && frame.maxY > topY)
        return expectedOffset
    }

    @MainActor
    private func mountTurnTwoStream(
        state: ChatTranscriptUIState, controller: ChatTranscriptViewController, listView: UICollectionView,
        preambles: [String], liveBody: String
    ) async throws -> StreamFinishFixture {
        var run = StreamingReply(id: "r2")
        var seq = 1
        for text in preambles {
            run.apply(reviewDelta("r2", seq: seq, text: text))
            run.apply(reviewDelta("r2", seq: seq + 1, text: "", replace: true))
            seq += 2
        }
        run.apply(reviewDelta("r2", seq: seq, text: liveBody))
        var chat = baseTwoTurnChat(lines: 10)
        chat.messages.append(
            ChatMessage(
                role: "user", id: "u2", content: [.text("Turn 2")], timestamp: 10_000, idempotencyKey: "r2:user"))
        chat.run = run
        controller.apply(reviewConfig(state: state, chat: chat))
        try await awaitReviewSettled(controller)
        let turnID = try #require(controller.lastItemIDs.last)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: turnID)))
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await waitForReview {
            listView.layoutIfNeeded()
            return markdown.displayedSource?.text == liveBody && !markdown.elements.isEmpty
                && (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > 800
                && controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
        }
        let liveHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        return StreamFinishFixture(
            chat: chat, run: run, turnID: turnID, path: path, markdown: markdown, liveHeight: liveHeight
        )
    }

    @MainActor
    private func waitForSettledVisibleRowLayout(
        _ controller: ChatTranscriptViewController, listView: UICollectionView,
        fixture: StreamFinishFixture, text: String, minimumHeight: CGFloat
    ) async throws -> CGFloat {
        try await waitForReview {
            if let cell = listView.cellForItem(at: fixture.path) {
                cell.contentView.setNeedsLayout()
                cell.contentView.layoutIfNeeded()
                cell.invalidateIntrinsicContentSize()
            }
            listView.layoutIfNeeded()
            let height = listView.layoutAttributesForItem(at: fixture.path)?.frame.height ?? 0
            return fixture.markdown.displayedSource?.text == text && fixture.markdown.displayedIsSettled
                && height >= minimumHeight && !controller.isApplyingSnapshot
                && controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
        }
        try await awaitReviewSettled(controller)
        listView.layoutIfNeeded()
        return try #require(listView.layoutAttributesForItem(at: fixture.path)?.frame.height)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func gatedFirstParseTerminalTransitionSuppressesPrimaryRawFallbackUnlikeColdHistory() async throws {
        let (liveGate, coldGate) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        defer {
            liveGate.continuation.finish()
            coldGate.continuation.finish()
        }
        let text = "**Fast** `formatted` reply"
        let msg = ChatMessage(
            role: "assistant", id: "a-fast", content: [.text(text)], runId: "r-fast", stopReason: "stop"
        )
        let (liveState, liveTurn) = try makeGatedTurn(stream: liveGate.stream, message: msg, wasLive: true)
        let (coldState, coldTurn) = try makeGatedTurn(stream: coldGate.stream, message: msg, wasLive: false)
        #expect(liveState.wasLiveTurn(id: liveTurn.id) && !coldState.wasLiveTurn(id: coldTurn.id))
        let liveHost = UIHostingController(rootView: AssistantTurnView(turn: liveTurn, uiState: liveState))
        let coldHost = UIHostingController(rootView: AssistantTurnView(turn: coldTurn, uiState: coldState))
        liveHost.safeAreaRegions = []
        coldHost.safeAreaRegions = []
        let window = try mountGatedHosts([liveHost, coldHost])
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let fit = CGSize(width: 320, height: 400)
        #expect(liveHost.sizeThatFits(in: fit).height < 2 && coldHost.sizeThatFits(in: fit).height >= 16)

        liveGate.continuation.yield()
        liveGate.continuation.finish()
        let pres = liveState.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: liveTurn.id, child: "prose-0")
        )
        try await waitForReview { pres.displayedSource?.text == text && pres.displayedIsSettled }
        #expect(!pres.elements.isEmpty && liveHost.sizeThatFits(in: fit).height >= 16)
    }

    @MainActor
    private func makeGatedTurn(
        stream: AsyncStream<Void>, message: ChatMessage, wasLive: Bool
    ) throws -> (ChatTranscriptUIState, AssistantTurn) {
        let state = ChatTranscriptUIState {
            ChatMarkdownPresentation { source in
                for await _ in stream { break }
                return await ChatMarkdownParser.shared.parse(source, authoritative: true)
            }
        }
        var chat = wasLive ? Chat(run: StreamingReply(id: "r-fast")) : Chat(messages: [message])
        let turnID = try #require(state.syncTimeline(scopeKey: "s", chat: chat, isConnected: true).last)
        if wasLive {
            chat.run = nil
            chat.messages = [message]
            _ = state.syncTimeline(scopeKey: "s", chat: chat, isConnected: true)
        }
        guard case .assistantTurn(let turn) = state.box(for: turnID)?.item else {
            throw GatewayError.invalidResponse
        }
        return (state, turn)
    }

    @MainActor
    private func mountGatedHosts(_ hosts: [UIViewController]) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        for host in hosts {
            root.addChild(host)
            host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
        }
        window.rootViewController = root
        window.isHidden = false
        root.view.layoutIfNeeded()
        return window
    }
}
