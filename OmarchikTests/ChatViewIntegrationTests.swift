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
        func isButtonEnabled(accessibilityLabel label: String) -> Bool {
            findEnabledAccessibilityElement(labeled: label, in: host.view) != nil
        }
        func tapButton(accessibilityLabel label: String) -> Bool {
            guard let element = findEnabledAccessibilityElement(labeled: label, in: host.view) else { return false }
            if let control = element as? UIControl {
                control.sendActions(for: .primaryActionTriggered)
                return true
            }
            return element.accessibilityActivate()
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

        func setHostHeight(_ height: CGFloat, listView: UICollectionView) {
            host.view.frame = CGRect(x: 0, y: 0, width: 390, height: height)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            listView.layoutIfNeeded()
        }

        func tearDown() {
            findTranscriptController()?.teardown()
            window?.isHidden = true
            window?.rootViewController = nil
        }

        private func findChild<T: UIViewController>(ofType type: T.Type, in root: UIViewController) -> T? {
            (root as? T) ?? root.children.lazy.compactMap { findChild(ofType: type, in: $0) }.first
        }

        private func findSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
            (root as? T) ?? root.subviews.lazy.compactMap { findSubview(ofType: type, in: $0) }.first
        }

        private func findEnabledAccessibilityElement(labeled label: String, in object: AnyObject) -> NSObject? {
            guard let obj = object as? NSObject else { return nil }
            if obj.accessibilityLabel == label {
                if let control = obj as? UIControl { if control.isEnabled { return control } } else { return obj }
            }
            let subviewMatch = (obj as? UIView)?.subviews.lazy.compactMap {
                findEnabledAccessibilityElement(labeled: label, in: $0)
            }.first
            if let subviewMatch { return subviewMatch }
            let elementMatch = (obj.accessibilityElements ?? []).lazy.compactMap {
                findEnabledAccessibilityElement(labeled: label, in: $0 as AnyObject)
            }.first
            if let elementMatch { return elementMatch }
            let count = obj.accessibilityElementCount()
            guard count != NSNotFound, count > 0 else { return nil }
            return (0..<count).lazy.compactMap {
                obj.accessibilityElement(at: $0).flatMap {
                    findEnabledAccessibilityElement(labeled: label, in: $0 as AnyObject)
                }
            }.first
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
        let host = UIHostingController(
            rootView: AnyView(
                NavigationStack { ChatView(session: session, store: harness.store, diagnostics: SilentDiagnostics()) }
            ))
        let window = TranscriptTestHost.attachToWindow(
            host, frame: CGRect(x: 0, y: 0, width: 390, height: 844), makeKey: true
        )
        let hosted = HostedChat(host: host, window: window)
        let openReq = try await harness.nextRequest(method: "chat.history")
        harness.replyHistory(id: openReq.id, messages: "[\(initialMessages.joined(separator: ","))]")
        let (controller, listView) = try await hosted.awaitLoaded(
            expectedItemCount: initialMessages.count, requireComposer: requireComposer
        )
        controller.keyboardNotificationCenter = NotificationCenter()
        controller.startKeyboardObservation()
        (
            controller.keyboardState.currentOverlap, controller.keyboardState.targetOverlap,
            controller.keyboardState.isTransitioning
        ) = (0, 0, false)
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
        var fields = [#""id":"\#(id)""#, #""role":"\#(role)""#, #""content":[{"type":"text","text":"\#(escaped)"}]"#]
        if let idempotencyKey { fields.append(#""idempotencyKey":"\#(idempotencyKey)""#) }
        if let runId { fields += [#""runId":"\#(runId)""#, #""stopReason":"stop""#] }
        return "{\(fields.joined(separator: ","))}"
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func initialOpenShortAndLongChatsRespectRealNavigationAndComposerSafeArea() async throws {
        try await StoreHarness.withConnected { harness in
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
            #expect(shortList.adjustedContentInset.top > 0 && shortController.bottomReserveInset == 0)
            #expect(!shortController.scrollState.showReturnButton)
            #expect(abs(shortList.contentOffset.y - (-shortList.adjustedContentInset.top)) <= 1.5)
            shortOpened.hosted.tearDown()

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
            #expect(longController.bottomReserveInset == 0 && !longController.scrollState.showReturnButton)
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
    @MainActor func realSendButtonDismissesFocusOnAcceptedAndRetainsOnFailure() async throws {
        try await StoreHarness.withConnected { harness in
            let session = ChatSession(key: "s-send-1", title: "Send")
            let opened = try await openHostedChat(
                session: session, initialMessages: [], requireComposer: true, harness: harness
            )
            defer { opened.hosted.tearDown() }
            let (controller, listView) = (opened.controller, opened.listView)
            let textView = try #require(opened.hosted.findComposerTextView())

            #expect(textView.becomeFirstResponder() && textView.isFirstResponder)
            textView.text = "Turn one via real button"
            textView.delegate?.textViewDidChange?(textView)
            try await TranscriptTestHost.waitUntil { opened.hosted.isButtonEnabled(accessibilityLabel: "Send") }
            #expect(opened.hosted.tapButton(accessibilityLabel: "Send"))
            let failReq = try await harness.nextRequest(method: "chat.send")
            try await TranscriptTestHost.waitUntil { !textView.isFirstResponder && textView.text.isEmpty }
            #expect(!textView.isFirstResponder && textView.text.isEmpty)
            harness.replyError(id: failReq.id, code: "REJECTED")
            try await TranscriptTestHost.waitUntil {
                !harness.store.chat(session.key).sending
                    && textView.text == "Turn one via real button"
                    && opened.hosted.isButtonEnabled(accessibilityLabel: "Send")
            }
            #expect(!textView.isFirstResponder && textView.text == "Turn one via real button")

            #expect(opened.hosted.tapButton(accessibilityLabel: "Send"))
            let turn1Req = try await harness.nextRequest(method: "chat.send")
            harness.replyJSON(id: turn1Req.id, payload: #"{"runId":"run-1"}"#)
            try await TranscriptTestHost.waitUntil {
                !textView.isFirstResponder && textView.text.isEmpty && !harness.store.chat(session.key).sending
            }
            try await TranscriptTestHost.awaitSettled(controller)
            #expect(controller.bottomReserveInset == 0 && listView.contentInset.bottom == 0)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func multiLineTurnTwoSendViaRealButtonHoldsIntermediateAnchor() async throws {
        try await StoreHarness.withConnected { harness in
            let opened = try await openHostedChat(
                session: ChatSession(key: "s-multiline", title: "Multi-line"),
                initialMessages: makeMultiLineInitialHistory(), requireComposer: true, harness: harness)
            defer { opened.hosted.tearDown() }
            let (controller, listView) = (opened.controller, opened.listView)
            let textView = try #require(opened.hosted.findComposerTextView())
            let restingInset = controller.lastComposerInset
            opened.hosted.setHostHeight(538, listView: listView)
            #expect(textView.becomeFirstResponder() && textView.isFirstResponder)
            textView.text = (1...6).map { "Multi-line draft line \($0) expanding the composer." }.joined(
                separator: "\n")
            textView.delegate?.textViewDidChange?(textView)
            try await TranscriptTestHost.waitUntil {
                controller.lastComposerInset > restingInset + 40
                    && opened.hosted.isButtonEnabled(accessibilityLabel: "Send")
            }
            #expect(opened.hosted.tapButton(accessibilityLabel: "Send"))
            let turn2Req = try await harness.nextRequest(method: "chat.send")
            try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true) {
                controller.lastItemIDs.count == 4 && controller.sendAnchor != nil
            }
            let userRowID = try #require(controller.sendAnchor?.rowID)
            let rowTop: @Sendable @MainActor () -> CGFloat? = {
                try? TranscriptTestHost.rowTopOffset(rowID: userRowID, scope: controller.lastScopeKey, in: controller)
            }
            #expect(abs((try #require(rowTop())) - 12) <= 2.0)
            var maxTopError: CGFloat = 0
            let observer = listView.observe(\.contentOffset, options: [.new]) { _, _ in
                MainActor.assumeIsolated { if let top = rowTop() { maxTopError = max(maxTopError, abs(top - 12)) } }
            }
            defer { observer.invalidate() }
            harness.replyJSON(id: turn2Req.id, payload: #"{"runId":"run-2"}"#)
            try await TranscriptTestHost.awaitSettled(controller, includePassiveFlush: true) {
                !textView.isFirstResponder && textView.text.isEmpty
                    && abs(controller.lastComposerInset - restingInset) <= 1.0
            }
            listView.layoutIfNeeded()
            #expect(abs((try #require(rowTop())) - 12) <= 2.0)
            for height: CGFloat in [690, 844] {
                opened.hosted.setHostHeight(height, listView: listView)
                #expect(abs((try #require(rowTop())) - 12) <= 2.0)
            }
            let diag = "maxTopError=\(maxTopError) reserve=\(controller.bottomReserveInset)"
            #expect(
                maxTopError <= 2.5 && controller.sendAnchor?.rowID == userRowID && controller.bottomReserveInset > 0,
                "\(diag)")
        }
    }

    private func makeMultiLineInitialHistory() -> [String] {
        let turn1Reply = (1...8).map { "Turn one line \($0) pushing Turn 2 below top." }.joined(separator: "\n")
        return [
            historyMessageJSON(id: "u1", role: "user", text: "First prompt"),
            historyMessageJSON(id: "a1", role: "assistant", text: turn1Reply, runId: "r1")
        ]
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func keyboardRisePinsRealBottomWithoutStealingMidTranscriptReader() async throws {
        try await StoreHarness.withConnected { harness in
            let longMessages = (0..<24).map { idx in
                historyMessageJSON(
                    id: "kr-\(idx)", role: "user",
                    text: "Keyboard rise row \(idx) filling multiple screens of transcript."
                )
            }
            let opened = try await openHostedChat(
                session: ChatSession(key: "s-kb-rise", title: "KB Rise"),
                initialMessages: longMessages, requireComposer: true, harness: harness
            )
            defer { opened.hosted.tearDown() }
            let (controller, listView) = (opened.controller, opened.listView)
            let beforeRise = controller.currentViewport(listView)
            #expect(abs(beforeRise.offsetY - beforeRise.targetOffsetForRealBottom) <= 2.0)

            // 1) Bounds-height shrink at constant width while pinned at real bottom keeps real bottom visible.
            opened.hosted.setHostHeight(538, listView: listView)
            let afterRise = controller.currentViewport(listView)
            #expect(afterRise.targetOffsetForRealBottom > beforeRise.targetOffsetForRealBottom + 250)
            #expect(abs(listView.contentOffset.y - afterRise.targetOffsetForRealBottom) <= 2.0)
            #expect(!controller.scrollState.showReturnButton)

            // 2) Restoring height and scrolling mid-transcript must NOT steal scroll on keyboard rise.
            opened.hosted.setHostHeight(844, listView: listView)
            let readingOffset = max(0, controller.currentViewport(listView).targetOffsetForRealBottom - 180)
            controller.scrollViewWillBeginDragging(listView)
            listView.setContentOffset(CGPoint(x: 0, y: readingOffset), animated: false)
            listView.layoutIfNeeded()
            controller.scrollViewDidScroll(listView)
            controller.scrollViewDidEndDragging(listView, willDecelerate: false)
            let settledReadingOffset = listView.contentOffset.y

            opened.hosted.setHostHeight(538, listView: listView)
            let diag =
                "y=\(listView.contentOffset.y) reading=\(settledReadingOffset) h=\(listView.bounds.height) "
                + "target=\(controller.currentViewport(listView).targetOffsetForRealBottom)"
            #expect(abs(listView.contentOffset.y - settledReadingOffset) <= 1.5, "\(diag)")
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
