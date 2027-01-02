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
        private(set) var lastJumpSummary = ""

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
            let layoutHeight = (scrollView as? UICollectionView)?.collectionViewLayout.collectionViewContentSize.height
            let isInLayout = (scrollView as? TranscriptCollectionView)?.isInLayoutSubviews == true
            // Mid-layoutSubviews KVO can fire after UIKit restores contentOffset for freshly self-sized
            // layoutHeight but before UIKit syncs scrollView.contentSize from its pre-self-sizing estimate.
            let contentHeight: CGFloat =
                if isInLayout, let layoutHeight {
                    layoutHeight
                } else {
                    layoutHeight.map { min(scrollView.contentSize.height, $0) } ?? scrollView.contentSize.height
                }
            let maxOffset = max(
                minOffset,
                contentHeight - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            )
            let currentY = offsetY ?? scrollView.contentOffset.y
            let clampedExpected = min(expectedOffset, maxOffset)
            let jump = abs(currentY - clampedExpected)
            if jump > maxUnexpectedJump {
                maxUnexpectedJump = jump
                lastJumpSummary =
                    "jump=\(jump) y=\(currentY) exp=\(expectedOffset) max=\(maxOffset) "
                    + "h=\(contentHeight)"
            }
        }

        func stop() { token?.invalidate() }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func turnTwoBottomScrolledStreamFinishAndCoalescedStepRender() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let preambles = (1...4).map { "Tool preamble \($0) explaining intermediate step." }
        let line = "with detailed multi-line analysis and enough trailing words to wrap cleanly."
        let baseBody = (0..<24).map { "Final **paragraph \($0)** \(line)" }.joined(separator: "\n\n")
        let liveBody = baseBody + "\n\nTrailing live"
        let pendingBody = liveBody + "\n\nPending summary paragraph extending visible layout height."
        let committedBody = pendingBody + "\n\nCommitted summary paragraph extending visible layout height."

        var fixture = try await mountTurnTwoStream(
            state: state, controller: controller, listView: listView, preambles: preambles, liveBody: liveBody
        )
        let expectedOffset = scrollNearBottomAndAssertStraddling(host: host, listView: listView, path: fixture.path)
        let tracker = OffsetJumpTracker(listView: listView, expectedOffset: expectedOffset)
        defer { tracker.stop() }

        let overlayFinal = ChatMessage(
            role: "assistant", id: "a2", content: [.text((preambles + [pendingBody]).joined(separator: "\n\n"))],
            runId: "r2", recordTimestampMs: 93_000, stopReason: "stop"
        )
        fixture.run.apply(TranscriptTestHost.makeFinalEvent("r2", seq: 50, message: overlayFinal))
        fixture.chat.run = nil
        fixture.chat.recordFinishedReply(fixture.run)
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: fixture.chat))
        let pendingHeight = try await waitForNaturalSettledRowLayout(
            controller, listView: listView, fixture: fixture, text: pendingBody, minimumHeight: fixture.liveHeight + 10
        )
        tracker.sample(listView)
        #expect(tracker.maxUnexpectedJump <= 2 && !fixture.markdown.elements.isEmpty, "\(tracker.lastJumpSummary)")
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
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: fixture.chat))
        _ = try await waitForNaturalSettledRowLayout(
            controller, listView: listView, fixture: fixture, text: committedBody, minimumHeight: pendingHeight + 10
        )
        tracker.sample(listView)
        #expect(tracker.maxUnexpectedJump <= 2 && !fixture.markdown.elements.isEmpty, "\(tracker.lastJumpSummary)")
    }

    @MainActor
    private struct AnchoredLiveFixture {
        var chat: Chat
        var run: StreamingReply
        let turn: LocalUserTurn
        let path: IndexPath
        let markdown: ChatMarkdownPresentation
        let tallHeight: CGFloat
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func localSendReserveManualLowerReadShrinkingTerminalAndHistoryCommit() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let listView = try #require(host.controller.collectionView)
        var fixture = try await mountAnchoredTallLiveTurn(on: host, listView: listView)

        // Manual drag down to a lower reading offset straddling the tall live turn.
        host.controller.scrollViewWillBeginDragging(listView)
        let readingOffset = scrollNearBottomAndAssertStraddling(listView: listView, path: fixture.path)
        host.controller.scrollViewDidScroll(listView)
        host.controller.scrollViewDidEndDragging(listView, willDecelerate: false)

        let tracker = OffsetJumpTracker(listView: listView, expectedOffset: readingOffset)
        defer { tracker.stop() }

        // Shrinking terminal finish via pending overlay, then authoritative chat.history commit.
        let shortFinalText = (0..<6).map { "Concise final paragraph \($0) after tool wrap-up." }
            .joined(separator: "\n\n")
        let finalMsg = ChatMessage(
            role: "assistant", id: "a2", content: [.text(shortFinalText)],
            runId: "d2", recordTimestampMs: 25_000, stopReason: "stop"
        )
        fixture.run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 2, text: "", replace: true))
        fixture.run.apply(TranscriptTestHost.makeFinalEvent("d2", seq: 3, message: finalMsg))
        fixture.chat.run = nil
        fixture.chat.recordFinishedReply(fixture.run)
        host.apply(chat: fixture.chat)
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            let height = listView.layoutAttributesForItem(at: fixture.path)?.frame.height ?? fixture.tallHeight
            return fixture.markdown.displayedSource?.text == shortFinalText && fixture.markdown.displayedIsSettled
                && height < fixture.tallHeight - 200 && host.controller.passiveFlush.pendingRows.isEmpty
                && host.controller.passiveFlush.flushTask == nil
        }
        try await host.awaitFullySettled()
        listView.layoutIfNeeded()
        tracker.sample(listView)
        assertZeroReserveAndLegalMaxOffset(on: host.controller, listView: listView)

        let echoedUser = ChatMessage(
            role: "user", id: "u2", content: [.text(fixture.turn.text)], timestamp: 10_000, idempotencyKey: "d2:user"
        )
        fixture.chat.messages += [echoedUser, finalMsg]
        fixture.chat.reconcileLocalTurns(authoritativeTail: true, inFlightRunID: nil)
        fixture.chat.reconcileFinishedReplies()
        host.apply(chat: fixture.chat)
        try await host.awaitFullySettled()
        listView.layoutIfNeeded()
        tracker.sample(listView)

        let diag =
            "\(tracker.lastJumpSummary) endY=\(listView.contentOffset.y) "
            + "endH=\(listView.contentSize.height) reserve=\(host.controller.bottomReserveInset)"
        #expect(tracker.maxUnexpectedJump <= 2, "\(diag)")
        assertZeroReserveAndLegalMaxOffset(on: host.controller, listView: listView)
        #expect(!fixture.markdown.elements.isEmpty && fixture.markdown.displayedIsSettled)
        #expect(fixture.markdown.displayedSource?.text == shortFinalText)
    }

    @MainActor
    private func assertZeroReserveAndLegalMaxOffset(
        on controller: ChatTranscriptViewController, listView: UICollectionView
    ) {
        let rawMax = max(
            -listView.adjustedContentInset.top,
            listView.contentSize.height - listView.bounds.height + listView.adjustedContentInset.bottom
        )
        let viewport = controller.currentViewport(listView)
        #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        #expect(abs(rawMax - viewport.targetOffsetForRealBottom) <= 0.5)
        #expect(listView.contentOffset.y <= rawMax + 0.5)
    }

    @MainActor
    private func mountAnchoredTallLiveTurn(
        on host: TranscriptTestHost, listView: UICollectionView
    ) async throws -> AnchoredLiveFixture {
        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 10)
        host.apply(chat: chat)
        try await host.awaitFullySettled()

        let turn2 = LocalUserTurn(draftID: "d2", text: "Turn 2 combined natural layout", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        host.apply(chat: chat, intent: TranscriptTestHost.makeSendIntent(turn2))
        try await host.awaitFullySettled()
        #expect(host.controller.bottomReserveInset > 0 && host.controller.sendAnchor?.rowID == turn2.presentationID)

        let tallLive = (0..<24).map { "Live streaming paragraph \($0) extending well past viewport." }
            .joined(separator: "\n\n")
        var run = StreamingReply(id: "d2")
        run.apply(TranscriptTestHost.makeDeltaEvent("d2", seq: 1, text: tallLive))
        chat.run = run
        host.apply(chat: chat)
        let turnID = try #require(host.controller.lastItemIDs.last)
        let path = try #require(host.controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: turnID)))
        let markdown = host.state.markdownPresentation(
            for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return markdown.displayedSource?.text == tallLive && !markdown.elements.isEmpty
                && (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > 800
                && host.controller.passiveFlush.pendingRows.isEmpty && host.controller.passiveFlush.flushTask == nil
        }
        let tallHeight = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        return AnchoredLiveFixture(
            chat: chat, run: run, turn: turn2, path: path, markdown: markdown, tallHeight: tallHeight
        )
    }

    @MainActor
    private func scrollNearBottomAndAssertStraddling(
        host: TranscriptTestHost? = nil, listView: UICollectionView, path: IndexPath
    ) -> CGFloat {
        let maxY = listView.contentSize.height - listView.bounds.height + listView.adjustedContentInset.bottom
        let targetY = max(200, maxY - 24)
        if let host {
            host.drag(to: targetY)
        } else {
            listView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        }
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
            run.apply(TranscriptTestHost.makeDeltaEvent("r2", seq: seq, text: text))
            run.apply(TranscriptTestHost.makeDeltaEvent("r2", seq: seq + 1, text: "", replace: true))
            seq += 2
        }
        run.apply(TranscriptTestHost.makeDeltaEvent("r2", seq: seq, text: liveBody))
        var chat = TranscriptTestHost.makeTwoTurnChat(lines: 10)
        chat.messages.append(
            ChatMessage(
                role: "user", id: "u2", content: [.text("Turn 2")], timestamp: 10_000, idempotencyKey: "r2:user"))
        chat.run = run
        controller.apply(TranscriptTestHost.makeConfig(state: state, chat: chat))
        try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true)
        let turnID = try #require(controller.lastItemIDs.last)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: turnID)))
        let markdown = state.markdownPresentation(for: ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0"))
        try await TranscriptTestHost.waitUntil {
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
    private func waitForNaturalSettledRowLayout(
        _ controller: ChatTranscriptViewController, listView: UICollectionView,
        fixture: StreamFinishFixture, text: String, minimumHeight: CGFloat
    ) async throws -> CGFloat {
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            let height = listView.layoutAttributesForItem(at: fixture.path)?.frame.height ?? 0
            return fixture.markdown.displayedSource?.text == text && fixture.markdown.displayedIsSettled
                && height >= minimumHeight && !controller.isApplyingSnapshot
                && controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
        }
        try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true)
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
        try await TranscriptTestHost.waitUntil { pres.displayedSource?.text == text && pres.displayedIsSettled }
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
        let root = UIViewController()
        for host in hosts {
            root.addChild(host)
            host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
        }
        return try #require(TranscriptTestHost.attachToWindow(root, frame: CGRect(x: 0, y: 0, width: 320, height: 200)))
    }
}
