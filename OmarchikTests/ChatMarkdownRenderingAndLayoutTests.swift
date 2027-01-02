import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct ChatMarkdownRenderingAndLayoutTests {
    @MainActor
    private func hostView<Content: View>(
        _ view: Content, width: CGFloat = 358
    ) -> (UIWindow, UIHostingController<Content>) {
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 800))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 800)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return (window, controller)
    }

    @MainActor
    private func scrollViews(in view: UIView) -> [UIScrollView] {
        var result: [UIScrollView] = []
        if let scroll = view as? UIScrollView { result.append(scroll) }
        for child in view.subviews { result.append(contentsOf: scrollViews(in: child)) }
        return result
    }

    private func extractTable(_ markdown: String) async throws -> ChatMarkdownTable {
        let elements = await ChatMarkdownParser().parse(.init(text: markdown))
        guard case .table(let table) = elements.first?.kind else { throw GatewayError.invalidResponse }
        return table
    }

    private func makeThinkingFixtureChat() -> Chat {
        let completedThinking = "## Plan\n\n- Check **bold** step\n- Run `swift test`"
        let standaloneThinking = "Standalone **note** with `code`"
        var chat = Chat(hasCompletedInitialLoad: true)
        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Check this")]),
            ChatMessage(
                role: "assistant", id: "t1", content: [.thinking(completedThinking)], runId: "r1", stopReason: "toolUse"
            ),
            ChatMessage(role: "assistant", id: "a1", content: [.text("Done.")], runId: "r1", stopReason: "stop"),
            ChatMessage(role: "custom", id: "s1", content: [.thinking(standaloneThinking)])
        ]
        var liveRun = StreamingReply(id: "r2")
        liveRun.apply(
            ChatEvent(
                sessionKey: "s", runId: "r2", seq: 1, state: .delta, phase: nil, deltaText: "",
                errorMessage: nil, stopReason: nil, replace: nil,
                message: ChatMessage(role: "assistant", content: [.thinking("Retained **thought**")], runId: "r2")
            )
        )
        liveRun.apply(
            ChatEvent(
                sessionKey: "s", runId: "r2", seq: 2, state: .delta, phase: nil, deltaText: "",
                errorMessage: nil, stopReason: nil, replace: true, message: nil
            )
        )
        liveRun.apply(
            ChatEvent(
                sessionKey: "s", runId: "r2", seq: 3, state: .delta, phase: nil, deltaText: "",
                errorMessage: nil, stopReason: nil, replace: nil,
                message: ChatMessage(role: "assistant", content: [.thinking("Live **reasoning** step")], runId: "r2")
            )
        )
        chat.run = liveRun
        return chat
    }

    @MainActor
    @Test func thinkingMarkdownRendersAndCachesAcrossCompletedLiveRetainedAndStandaloneSites() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)

        host.apply(chat: makeThinkingFixtureChat())
        try await host.awaitSettled()

        let completedRowID = try #require(controller.lastItemIDs.first { $0.contains("r1") })
        let standaloneRowID = try #require(controller.lastItemIDs.first { $0.contains("s1") })
        let liveRowID = try #require(controller.lastItemIDs.last)
        let completedTurn: AssistantTurn = try #require(
            state.box(for: completedRowID).flatMap {
                if case .assistantTurn(let turn) = $0.item { turn } else { nil }
            }
        )
        let thinkingStepID: String = try #require(
            completedTurn.workSteps.compactMap { if case .thinking(let id, _) = $0 { id } else { nil } }.first
        )

        state.toggleCompletedExpanded(turnID: completedRowID)
        state.toggleLiveExpanded(turnID: liveRowID)
        listView.layoutIfNeeded()

        let completedKey = ChatTranscriptUIState.scopedKey(rowID: completedRowID, child: "thinking-\(thinkingStepID)")
        let retainedKey = ChatTranscriptUIState.scopedKey(rowID: liveRowID, child: "live-retained-thinking-0")
        let liveKey = ChatTranscriptUIState.scopedKey(rowID: liveRowID, child: "live-thinking-0")
        let standaloneKey = ChatTranscriptUIState.scopedKey(rowID: standaloneRowID, child: "standalone-thinking-0")

        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return state.markdownPresentation(for: completedKey).elements.count == 2
                && state.markdownPresentation(for: retainedKey).elements.count == 1
                && state.markdownPresentation(for: liveKey).elements.count == 1
                && state.markdownPresentation(for: standaloneKey).elements.count == 1
        }

        let completedElements = state.markdownPresentation(for: completedKey).elements
        #expect(completedElements[0].kind == .heading(level: 2, text: AttributedString("Plan")))
        if case .list(let items) = completedElements[1].kind {
            #expect(items.count == 2)
        } else {
            Issue.record("Expected bullet list in completed thinking Markdown")
        }
        if case .paragraph(let livePara) = state.markdownPresentation(for: liveKey).elements.first?.kind {
            #expect(String(livePara.characters) == "Live reasoning step")
            #expect(livePara.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        } else {
            Issue.record("Expected formatted live thinking paragraph")
        }
    }

    @MainActor
    @Test func markdownTableWrapsLongCellsAndReportsOverflowOnlyWhenWiderThanViewport() async throws {
        let shortTable = try await extractTable("| Key | Value |\n| --- | --- |\n| One | Short |")
        let longSentence =
            "This is a very long description sentence that must wrap across multiple lines "
            + "inside the column ceiling without pushing the table horizontally offscreen."
        let narrowTable = try await extractTable("| Key | Description |\n| --- | --- |\n| ID | \(longSentence) |")
        let wideCell = "Long prose cell wrapping cleanly past two hundred points in each column"
        let wideTable = try await extractTable(
            "| Alpha | Beta | Gamma | Delta |\n| :--- | :---: | ---: | :--- |\n"
                + "| \(wideCell) | \(wideCell) | \(wideCell) | \(wideCell) |"
        )

        let targetWidth: CGFloat = 358
        let bounds = CGSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
        let shortHeight = UIHostingController(rootView: ChatMarkdownTableView(table: shortTable))
            .sizeThatFits(in: bounds).height
        let narrowHeight = UIHostingController(rootView: ChatMarkdownTableView(table: narrowTable))
            .sizeThatFits(in: bounds).height
        let wideHeight = UIHostingController(rootView: ChatMarkdownTableView(table: wideTable))
            .sizeThatFits(in: bounds).height

        #expect(narrowHeight > shortHeight + 40)
        #expect(wideHeight > shortHeight + 24)

        let (narrowWindow, narrowVC) = hostView(ChatMarkdownTableView(table: narrowTable), width: targetWidth)
        let (wideWindow, wideVC) = hostView(ChatMarkdownTableView(table: wideTable), width: targetWidth)
        defer {
            narrowWindow.isHidden = true
            wideWindow.isHidden = true
        }
        try await Task.sleep(for: .milliseconds(30))
        narrowVC.view.layoutIfNeeded()
        wideVC.view.layoutIfNeeded()

        let narrowScroll = try #require(scrollViews(in: narrowVC.view).first)
        let wideScroll = try #require(scrollViews(in: wideVC.view).first)
        #expect(narrowScroll.contentSize.width <= targetWidth + 2)
        #expect(wideScroll.contentSize.width > targetWidth + 50)
        #expect(
            HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: wideScroll.contentSize.width,
                trailingInset: wideScroll.adjustedContentInset.right,
                containerWidth: wideScroll.bounds.width,
                offsetX: wideScroll.contentOffset.x
            )
        )
    }

    @MainActor
    @Test func codeBlockScrollViewOverflowsOnlyForLongLines() async throws {
        let shortCode = ChatCodeBlock(code: "let value = 42", language: "swift")
        let longCode = ChatCodeBlock(
            code: "let veryLongIdentifier = \"\(String(repeating: "abcdefghij", count: 14))\"",
            language: "swift"
        )
        let (shortWindow, shortVC) = hostView(shortCode, width: 358)
        let (longWindow, longVC) = hostView(longCode, width: 358)
        defer {
            shortWindow.isHidden = true
            longWindow.isHidden = true
        }
        try await Task.sleep(for: .milliseconds(30))
        shortVC.view.layoutIfNeeded()
        longVC.view.layoutIfNeeded()

        let shortScroll = try #require(scrollViews(in: shortVC.view).first)
        let longScroll = try #require(scrollViews(in: longVC.view).first)
        #expect(shortScroll.contentSize.width <= shortScroll.bounds.width + 2)
        #expect(longScroll.contentSize.width > longScroll.bounds.width + 50)
    }

    @MainActor
    private func waitForRowHeightGrowth(
        in listView: UICollectionView, path: IndexPath, above baseline: CGFloat
    ) async throws -> CGFloat {
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return (listView.layoutAttributesForItem(at: path)?.frame.height ?? 0) > baseline
        }
        return try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
    }

    @MainActor
    @Test func sameCoordinateDetailsAcrossIndependentSlotsInOneTurnDoNotAliasAndSurviveCompaction() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let body = (1...6).map { "Hidden detail line \($0) with enough height." }.joined(separator: "\n\n")
        let block = "<details>\n<summary>More details</summary>\n\n\(body)\n\n</details>"

        var chat = Chat(hasCompletedInitialLoad: true)
        chat.messages = [
            ChatMessage(role: "user", id: "u1", content: [.text("Show details")]),
            ChatMessage(
                role: "assistant", id: "a1", content: [.text(block), .text(block)], runId: "r1", stopReason: "stop"
            )
        ]
        host.apply(chat: chat)
        try await host.awaitSettled()

        let turnID = try #require(controller.lastItemIDs.last)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: turnID)))
        let prose0Key = ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-0")
        let prose1Key = ChatTranscriptUIState.scopedKey(rowID: turnID, child: "prose-1")
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return state.markdownPresentation(for: prose0Key).elements.count == 1
                && state.markdownPresentation(for: prose1Key).elements.count == 1
                && controller.passiveFlush.pendingRows.isEmpty
        }

        let elem0 = try #require(state.markdownPresentation(for: prose0Key).elements.first)
        let elem1 = try #require(state.markdownPresentation(for: prose1Key).elements.first)
        #expect(elem0.id == elem1.id)
        let key0 = ChatMarkdownDetailsKey.make(
            presentationKey: prose0Key, elementID: elem0.id, ancestryPath: "", siblingIndex: 0
        )
        let key1 = ChatMarkdownDetailsKey.make(
            presentationKey: prose1Key, elementID: elem1.id, ancestryPath: "", siblingIndex: 0
        )
        #expect(key0 != key1)

        let collapsed = try #require(listView.layoutAttributesForItem(at: path)?.frame.height)
        state.toggleDetailsExpanded(key: key0, defaultExpanded: false)
        #expect(state.isDetailsExpanded(key: key0, defaultExpanded: false))
        #expect(!state.isDetailsExpanded(key: key1, defaultExpanded: false))
        let oneExpanded = try await waitForRowHeightGrowth(in: listView, path: path, above: collapsed + 80)

        state.toggleDetailsExpanded(key: key1, defaultExpanded: false)
        _ = try await waitForRowHeightGrowth(in: listView, path: path, above: oneExpanded + 80)
        state.compactInactiveCaches()
        #expect(state.isDetailsExpanded(key: key0, defaultExpanded: false))
        #expect(state.isDetailsExpanded(key: key1, defaultExpanded: false))
    }

    @MainActor
    @Test func unclosedDetailsDefaultsOpenWhenSettledAndCollapsedWhileStreaming() async throws {
        let body = (1...5).map { "Unclosed paragraph \($0)." }.joined(separator: "\n\n")
        let unclosedMD = "<details>\n<summary>Unclosed</summary>\n\n\(body)"
        let elements = await ChatMarkdownParser().parse(.init(text: unclosedMD))
        guard case .details(let summary, let defaultOpen, let isClosed, let blocks) = elements.first?.kind else {
            Issue.record("Expected unclosed details")
            return
        }
        #expect(!defaultOpen && !isClosed)

        let presentation = ChatMarkdownPresentation()
        let streamingView = ChatMarkdownDetailsView(
            summary: summary, defaultOpen: defaultOpen, isClosed: isClosed, blocks: blocks,
            detailsKey: nil, uiState: nil, presentation: presentation,
            presentationStateKey: nil, ancestryPath: "0", isLive: true
        )
        let settledView = ChatMarkdownDetailsView(
            summary: summary, defaultOpen: defaultOpen, isClosed: isClosed, blocks: blocks,
            detailsKey: nil, uiState: nil, presentation: presentation,
            presentationStateKey: nil, ancestryPath: "0", isLive: false
        )

        let bounds = CGSize(width: 358, height: CGFloat.greatestFiniteMagnitude)
        let streamingHeight = UIHostingController(rootView: streamingView).sizeThatFits(in: bounds).height
        let settledHeight = UIHostingController(rootView: settledView).sizeThatFits(in: bounds).height
        #expect(settledHeight > streamingHeight + 80)
    }
}
