import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct ChatViewIntegrationTests {
    @MainActor
    private struct HostedChat {
        let host: UIHostingController<AnyView>
        let window: UIWindow?

        func findTranscriptController() -> ChatTranscriptViewController? {
            findChild(ofType: ChatTranscriptViewController.self, in: host)
        }

        func findComposerTextView() -> ImagePasteTextView? {
            findSubview(ofType: ImagePasteTextView.self, in: host.view)
        }

        func awaitLoaded(
            expectedItemCount: Int, requireComposer: Bool = false
        ) async throws -> (ChatTranscriptViewController, UICollectionView) {
            try await TranscriptTestHost.waitUntil {
                guard let controller = findTranscriptController() else { return false }
                let ready =
                    controller.hasMeasuredComposerInset && controller.lastComposerInset > 40
                    && controller.lastItemIDs.count == expectedItemCount && !controller.isApplyingSnapshot
                    && controller.scrollState.operation == .idle && controller.nextPendingConfig == nil
                    && controller.scheduledApplyTask == nil
                return ready && (!requireComposer || findComposerTextView() != nil)
            }
            let controller = try #require(findTranscriptController())
            let listView = try #require(controller.collectionView)
            host.view.layoutIfNeeded()
            listView.layoutIfNeeded()
            return (controller, listView)
        }

        func tearDown() {
            findTranscriptController()?.teardown()
            window?.isHidden = true
            window?.rootViewController = nil
        }

        private func findChild<T: UIViewController>(ofType type: T.Type, in root: UIViewController) -> T? {
            if let match = root as? T { return match }
            for child in root.children {
                if let found = findChild(ofType: type, in: child) { return found }
            }
            return nil
        }

        private func findSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
            if let match = root as? T { return match }
            for subview in root.subviews {
                if let found = findSubview(ofType: type, in: subview) { return found }
            }
            return nil
        }
    }

    @MainActor
    private struct OpenedChat {
        let hosted: HostedChat
        let controller: ChatTranscriptViewController
        let listView: UICollectionView
    }

    @MainActor
    private func openHostedChat(
        session: ChatSession, initialMessages: [String], requireComposer: Bool = false, harness: StoreHarness
    ) async throws -> OpenedChat {
        let root = AnyView(
            NavigationStack {
                ChatView(session: session, store: harness.store, diagnostics: SilentDiagnostics())
            }
        )
        let host = UIHostingController(rootView: root)
        let window = TranscriptTestHost.attachToWindow(
            host, frame: CGRect(x: 0, y: 0, width: 390, height: 844), makeKey: true
        )
        let hosted = HostedChat(host: host, window: window)
        let openReq = try await harness.nextRequest(method: "chat.history")
        harness.replyHistory(id: openReq.id, messages: "[\(initialMessages.joined(separator: ","))]")
        let (controller, listView) = try await hosted.awaitLoaded(
            expectedItemCount: initialMessages.count, requireComposer: requireComposer
        )
        return OpenedChat(hosted: hosted, controller: controller, listView: listView)
    }

    private func historyMessageJSON(
        id: String, role: String, text: String, runId: String? = nil, idempotencyKey: String? = nil
    ) -> String {
        let escaped =
            text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        var fields = [
            #""id":"\#(id)""#,
            #""role":"\#(role)""#,
            #""content":[{"type":"text","text":"\#(escaped)"}]"#
        ]
        if let idempotencyKey { fields.append(#""idempotencyKey":"\#(idempotencyKey)""#) }
        if let runId {
            fields.append(#""runId":"\#(runId)""#)
            fields.append(#""stopReason":"stop""#)
        }
        return "{\(fields.joined(separator: ","))}"
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func initialOpenShortAndLongChatsRespectRealNavigationAndComposerSafeArea() async throws {
        try await StoreHarness.withConnected { harness in
            // 1) Short chat opens top-aligned under real NavigationStack + safeAreaInset composer.
            let shortOpened = try await openHostedChat(
                session: ChatSession(key: "s-short", title: "Short"),
                initialMessages: [
                    historyMessageJSON(id: "u1", role: "user", text: "Ping"),
                    historyMessageJSON(id: "a1", role: "assistant", text: "Pong", runId: "r1")
                ],
                harness: harness
            )
            defer { shortOpened.hosted.tearDown() }
            let (shortController, shortList) = (shortOpened.controller, shortOpened.listView)
            #expect(abs(shortController.additionalSafeAreaInsets.bottom - shortController.lastComposerInset) <= 0.5)
            #expect(shortList.adjustedContentInset.bottom >= shortController.lastComposerInset - 0.5)
            #expect(shortList.adjustedContentInset.top > 0 && shortController.footerSpacerHeight == 0)
            #expect(!shortController.scrollState.showReturnButton)
            #expect(abs(shortList.contentOffset.y - (-shortList.adjustedContentInset.top)) <= 1.5)
            shortOpened.hosted.tearDown()

            // 2) Long chat opens at real bottom above the real .safeAreaInset composer without hiding the last row.
            let longMessages = (0..<24).map { idx in
                historyMessageJSON(
                    id: "lu-\(idx)", role: "user",
                    text: "Long history message \(idx) ensuring scroll past full viewport."
                )
            }
            let longOpened = try await openHostedChat(
                session: ChatSession(key: "s-long", title: "Long"), initialMessages: longMessages, harness: harness
            )
            defer { longOpened.hosted.tearDown() }
            let (longController, longList) = (longOpened.controller, longOpened.listView)

            let longViewport = longController.currentViewport(longList)
            #expect(longViewport.targetOffsetForRealBottom > longViewport.minimumOffsetY + 20)
            #expect(abs(longList.contentOffset.y - longViewport.targetOffsetForRealBottom) <= 2.0)
            #expect(longController.footerSpacerHeight == 0 && !longController.scrollState.showReturnButton)
            let lastID = try #require(longController.lastItemIDs.last)
            let lastPath = try #require(
                longController.dataSource?.indexPath(for: .row(scope: longController.lastScopeKey, id: lastID)))
            let lastFrame = try #require(longList.layoutAttributesForItem(at: lastPath)?.frame)
            #expect(lastFrame.maxY <= longController.unobscuredRect(in: longList).maxY + 2.0)
        }
    }

    @MainActor
    private func sendAndAwaitAccepted(
        text: String, draftID: UUID, sessionKey: String, runId: String, harness: StoreHarness
    ) async throws {
        let sendTask = Task { try await harness.store.send(text: text, images: [], id: draftID, to: sessionKey) }
        let sendReq = try await harness.nextRequest(method: "chat.send")
        harness.replyJSON(id: sendReq.id, payload: #"{"runId":"\#(runId)"}"#)
        guard case .accepted = try await sendTask.value else {
            Issue.record("Expected accepted send outcome")
            return
        }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func multiLineTurnTwoSendAndRealComposerCollapsePreservesSendAnchor() async throws {
        try await StoreHarness.withConnected { harness in
            let session = ChatSession(key: "s-multiline", title: "Multi-line")
            let turn1Reply = (1...8).map { "Turn one line \($0) pushing Turn 2 below top." }.joined(separator: "\n")
            let opened = try await openHostedChat(
                session: session,
                initialMessages: [
                    historyMessageJSON(id: "u1", role: "user", text: "First prompt"),
                    historyMessageJSON(id: "a1", role: "assistant", text: turn1Reply, runId: "r1")
                ],
                requireComposer: true, harness: harness
            )
            defer { opened.hosted.tearDown() }
            let (controller, listView) = (opened.controller, opened.listView)
            let textView = try #require(opened.hosted.findComposerTextView())
            let restingInset = controller.lastComposerInset

            let draftText = (1...6).map { "Multi-line draft line \($0) expanding the composer." }.joined(
                separator: "\n")
            textView.text = draftText
            textView.delegate?.textViewDidChange?(textView)
            try await TranscriptTestHost.waitUntil { controller.lastComposerInset > restingInset + 40 }
            #expect(abs(controller.additionalSafeAreaInsets.bottom - controller.lastComposerInset) <= 0.5)

            let draftID = UUID()
            let sendTask = Task {
                try await harness.store.send(text: draftText, images: [], id: draftID, to: session.key)
            }
            let sendReq = try await harness.nextRequest(method: "chat.send")
            let userRowID = "local:\(draftID.uuidString):user"
            try await TranscriptTestHost.waitUntil {
                controller.lastItemIDs.contains(userRowID) && !controller.isApplyingSnapshot
                    && controller.scrollState.operation == .idle && controller.spacerAnchor?.rowID == userRowID
            }
            let topBefore = try TranscriptTestHost.rowTopOffset(
                rowID: userRowID, scope: controller.lastScopeKey, in: controller)
            #expect(abs(topBefore - 12) <= 2.0)

            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"run-2"}"#)
            guard case .accepted = try await sendTask.value else { return }

            textView.text = ""
            textView.delegate?.textViewDidChange?(textView)
            try await TranscriptTestHost.waitUntil {
                abs(controller.lastComposerInset - restingInset) <= 1.0 && !controller.isApplyingSnapshot
                    && controller.scrollState.operation == .idle && controller.spacerReconcileTask == nil
                    && !controller.needsSpacerAnchorReconcile && controller.nextPendingConfig == nil
                    && controller.scheduledApplyTask == nil
            }
            listView.layoutIfNeeded()
            let topAfter = try TranscriptTestHost.rowTopOffset(
                rowID: userRowID, scope: controller.lastScopeKey, in: controller)
            #expect(abs(controller.additionalSafeAreaInsets.bottom - restingInset) <= 1.0 && abs(topAfter - 12) <= 2.0)
            #expect(controller.spacerAnchor?.rowID == userRowID && controller.footerSpacerHeight > 0)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func streamingToHistoryCompletionThroughHostedChatViewSettlesCleanly() async throws {
        try await StoreHarness.withConnected { harness in
            let session = ChatSession(key: "s-stream", title: "Streaming")
            let initial = [
                historyMessageJSON(id: "u1", role: "user", text: "Hello"),
                historyMessageJSON(id: "a1", role: "assistant", text: "Hi there!", runId: "r1")
            ]
            let opened = try await openHostedChat(session: session, initialMessages: initial, harness: harness)
            defer { opened.hosted.tearDown() }
            let (controller, listView) = (opened.controller, opened.listView)

            let draftID = UUID()
            try await sendAndAwaitAccepted(
                text: "Explain streaming", draftID: draftID, sessionKey: session.key,
                runId: "run-stream", harness: harness
            )

            let liveText = (1...10).map { "Streamed paragraph \($0) with markdown **bold**." }.joined(separator: "\n\n")
            let escapedLive = liveText.replacingOccurrences(of: "\n", with: "\\n")
            harness.emitChat(session: session.key, runId: "run-stream", seq: 1, state: "delta", deltaText: escapedLive)

            let assistantRowID = "local:\(draftID.uuidString):assistant"
            try await TranscriptTestHost.waitUntil {
                guard controller.lastItemIDs.contains(assistantRowID) else { return false }
                let markdown = controller.uiState.markdownPresentation(
                    for: ChatTranscriptUIState.scopedKey(rowID: assistantRowID, child: "prose-0"))
                return markdown.displayedSource?.text == liveText && !markdown.elements.isEmpty
            }
            let markdown = controller.uiState.markdownPresentation(
                for: ChatTranscriptUIState.scopedKey(rowID: assistantRowID, child: "prose-0"))

            let finalText = liveText + "\n\nCompleted final paragraph."
            let finalMsgJSON = historyMessageJSON(id: "a2", role: "assistant", text: finalText, runId: "run-stream")
            harness.emitChat(
                session: session.key, runId: "run-stream", seq: 2, state: "final", messageJSON: finalMsgJSON)
            let catchUpReq = try await harness.nextRequest(method: "chat.history")
            let fullHistory =
                initial + [
                    historyMessageJSON(
                        id: "u2", role: "user", text: "Explain streaming", idempotencyKey: "\(draftID.uuidString):user"
                    ),
                    finalMsgJSON
                ]
            harness.replyHistory(id: catchUpReq.id, messages: "[\(fullHistory.joined(separator: ","))]")

            try await TranscriptTestHost.waitUntil {
                harness.store.chat(session.key).run == nil && harness.store.chat(session.key).finishedReplies.isEmpty
                    && markdown.displayedSource?.text == finalText && markdown.displayedIsSettled
                    && !controller.isApplyingSnapshot && controller.scrollState.operation == .idle
                    && controller.passiveFlush.pendingRows.isEmpty && controller.passiveFlush.flushTask == nil
            }
            listView.layoutIfNeeded()
            #expect(!markdown.elements.isEmpty && markdown.displayedIsSettled && controller.lastItemIDs.count == 4)
            #expect(abs(controller.additionalSafeAreaInsets.bottom - controller.lastComposerInset) <= 0.5)
        }
    }
}
