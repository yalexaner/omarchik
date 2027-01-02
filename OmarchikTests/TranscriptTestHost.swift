import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

@MainActor
struct TranscriptTestHost {
    let state: ChatTranscriptUIState
    let controller: ChatTranscriptViewController
    let container: UIViewController
    let window: UIWindow?
    let center: NotificationCenter
    let baseFrame: CGRect

    static func make(
        state: ChatTranscriptUIState = ChatTranscriptUIState(),
        initialHeight: CGFloat = 700,
        frame: CGRect = CGRect(x: 0, y: 0, width: 390, height: 700),
        makeKey: Bool = false
    ) -> TranscriptTestHost {
        let center = NotificationCenter()
        let container = UIViewController()
        let controller = ChatTranscriptViewController(uiState: state)
        controller.keyboardNotificationCenter = center
        container.addChild(controller)
        container.view.frame = frame
        controller.view.frame = CGRect(x: 0, y: 0, width: frame.width, height: initialHeight)
        container.view.addSubview(controller.view)
        controller.didMove(toParent: container)
        let window: UIWindow? = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first.map { scene in
                let hosted = UIWindow(windowScene: scene)
                hosted.frame = frame
                hosted.rootViewController = container
                if makeKey { hosted.makeKeyAndVisible() } else { hosted.isHidden = false }
                return hosted
            }
        container.view.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        return TranscriptTestHost(
            state: state, controller: controller, container: container,
            window: window, center: center, baseFrame: frame
        )
    }

    static func attachToWindow(
        _ viewController: UIViewController,
        frame: CGRect = CGRect(x: 0, y: 0, width: 390, height: 700),
        makeKey: Bool = false
    ) -> UIWindow? {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = frame
            window.rootViewController = viewController
            if makeKey { window.makeKeyAndVisible() } else { window.isHidden = false }
            viewController.view.layoutIfNeeded()
            return window
        }
        viewController.loadViewIfNeeded()
        viewController.view.frame = frame
        viewController.view.layoutIfNeeded()
        return nil
    }

    func setHeight(_ height: CGFloat) {
        controller.view.frame = CGRect(x: 0, y: 0, width: baseFrame.width, height: height)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        controller.collectionView?.layoutIfNeeded()
    }

    func postKeyboard(_ name: Notification.Name, begin: CGFloat? = nil, end: CGFloat) {
        let local: (CGFloat) -> CGRect = {
            CGRect(x: 0, y: baseFrame.height - $0, width: baseFrame.width, height: max($0, 306))
        }
        let convert: (CGFloat) -> CGRect = { overlap in
            let rect = local(overlap)
            return window.map { $0.convert(rect, to: $0.screen.coordinateSpace) } ?? rect
        }
        var info: [AnyHashable: Any] = [UIResponder.keyboardFrameEndUserInfoKey: convert(end)]
        if let begin { info[UIResponder.keyboardFrameBeginUserInfoKey] = convert(begin) }
        center.post(name: name, object: nil, userInfo: info)
    }

    func postWillChange(from begin: CGFloat, to end: CGFloat) {
        postKeyboard(UIResponder.keyboardWillChangeFrameNotification, begin: begin, end: end)
    }

    func postDidChange(to end: CGFloat) {
        postKeyboard(UIResponder.keyboardDidChangeFrameNotification, end: end)
    }

    func openKeyboard(overlap: CGFloat = 306) {
        postWillChange(from: 0, to: overlap)
        setHeight(baseFrame.height - overlap)
        postDidChange(to: overlap)
    }

    func drag(to offsetY: CGFloat) {
        guard let listView = controller.collectionView else { return }
        controller.scrollViewWillBeginDragging(listView)
        listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: offsetY), animated: false)
        controller.scrollViewDidScroll(listView)
        controller.scrollViewDidEndDragging(listView, willDecelerate: false)
    }

    func tearDown() {
        controller.teardown()
        controller.willMove(toParent: nil)
        controller.view.removeFromSuperview()
        controller.removeFromParent()
        window?.isHidden = true
        window?.rootViewController = nil
    }

    func apply(
        scope: String = "c1::s1",
        chat: Chat,
        composerInset: CGFloat = 60,
        intent: LocalSendIntent? = nil,
        reduceMotion: Bool = true,
        onSelectText: @escaping (String) -> Void = { _ in },
        onConsume: @escaping (UUID) -> Void = { _ in }
    ) {
        controller.apply(
            Self.makeConfig(
                scope: scope, state: state, chat: chat, composerInset: composerInset,
                intent: intent, reduceMotion: reduceMotion, onSelectText: onSelectText, onConsume: onConsume
            ))
    }

    func awaitSettled(
        includePassiveFlush: Bool = false,
        until extra: () -> Bool = { true }
    ) async throws {
        try await Self.awaitSettled(controller, includePassiveFlush: includePassiveFlush, until: extra)
    }

    func awaitFullySettled() async throws {
        try await awaitSettled(includePassiveFlush: true)
    }

    static func makeConfig(
        scope: String = "c1::s1",
        state: ChatTranscriptUIState,
        chat: Chat,
        composerInset: CGFloat = 60,
        intent: LocalSendIntent? = nil,
        reduceMotion: Bool = true,
        onSelectText: @escaping (String) -> Void = { _ in },
        onConsume: @escaping (UUID) -> Void = { _ in }
    ) -> ChatTranscriptCollectionView {
        ChatTranscriptCollectionView(
            scopeKey: scope, chat: chat, isConnected: true, hasMeasuredComposerInset: true,
            composerInset: composerInset,
            pendingLocalSendIntent: intent, reduceMotion: reduceMotion, uiState: state,
            loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onSelectText: onSelectText,
            onLoadEarlier: {}, onRefresh: {}, onConsumeLocalSendIntent: onConsume
        )
    }

    static func waitUntil(
        timeout: Duration = .seconds(4),
        poll: Duration = .milliseconds(10),
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            CATransaction.flush()
            try await Task.sleep(for: poll)
        }
    }

    static func awaitSettled(
        _ controller: ChatTranscriptViewController,
        includePassiveFlush: Bool = false,
        until extra: () -> Bool = { true }
    ) async throws {
        try await waitUntil {
            let base =
                !controller.isApplyingSnapshot && controller.scrollState.operation == .idle
                && controller.nextPendingConfig == nil && controller.scheduledApplyTask == nil
                && controller.sendDispatchTask == nil && extra()
            guard base else { return false }
            if includePassiveFlush {
                guard controller.passiveFlush.pendingRows.isEmpty, controller.passiveFlush.flushTask == nil else {
                    return false
                }
            }
            return true
        }
    }

    static func rowTopOffset(
        rowID: String, scope: String = "c1::s1", in controller: ChatTranscriptViewController
    ) throws -> CGFloat {
        let listView = try #require(controller.collectionView)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: scope, id: rowID)))
        let attrs = try #require(listView.layoutAttributesForItem(at: path))
        return attrs.frame.minY - listView.contentOffset.y - listView.adjustedContentInset.top
    }

    static func rowFrameMinY(
        rowID: String, scope: String = "c1::s1", in controller: ChatTranscriptViewController
    ) throws -> CGFloat {
        let listView = try #require(controller.collectionView)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: scope, id: rowID)))
        return try #require(listView.layoutAttributesForItem(at: path)).frame.minY
    }

    static func rowHeight(
        rowID: String, scope: String = "c1::s1", in controller: ChatTranscriptViewController
    ) throws -> CGFloat {
        let listView = try #require(controller.collectionView)
        let path = try #require(controller.dataSource?.indexPath(for: .row(scope: scope, id: rowID)))
        return try #require(listView.layoutAttributesForItem(at: path)).frame.height
    }

    static func makeTwoTurnChat(lines: Int = 8) -> Chat {
        let body = (1...lines).map { "Turn one line \($0) pushing Turn 2 below top." }.joined(separator: "\n")
        return Chat(
            messages: [
                ChatMessage(role: "user", id: "u1", content: [.text("First prompt")], timestamp: 1_000),
                ChatMessage(role: "assistant", id: "a1", content: [.text(body)], runId: "r1", stopReason: "stop")
            ],
            hasCompletedInitialLoad: true
        )
    }

    static func makeSendIntent(_ turn: LocalUserTurn, sessionKey: String = "s1") -> LocalSendIntent {
        LocalSendIntent(
            sessionKey: sessionKey, attemptID: turn.attemptID, draftID: turn.draftID,
            userPresentationID: turn.presentationID
        )
    }

    static func makeDeltaEvent(_ runID: String, seq: Int, text: String, replace: Bool? = nil) -> ChatEvent {
        ChatEvent(
            sessionKey: "s1", runId: runID, seq: seq, state: .delta, phase: nil, deltaText: text,
            errorMessage: nil, stopReason: nil, replace: replace, message: nil
        )
    }

    static func makeFinalEvent(_ runID: String, seq: Int, message: ChatMessage) -> ChatEvent {
        ChatEvent(
            sessionKey: "s1", runId: runID, seq: seq, state: .final, phase: nil, deltaText: nil,
            errorMessage: nil, stopReason: "stop", replace: nil, message: message
        )
    }
}

@MainActor
final class WeakTranscriptUIStateBox {
    weak var value: ChatTranscriptUIState?
    init(_ value: ChatTranscriptUIState?) { self.value = value }
}

@MainActor
struct VoiceHostedChat {
    let host: UIHostingController<AnyView>
    let window: UIWindow?
    func findTranscriptController() -> ChatTranscriptViewController? {
        findChild(ChatTranscriptViewController.self, in: host)
    }
    func findComposerTextView() -> ImagePasteTextView? { findSubview(ImagePasteTextView.self, in: host.view) }
    func isButtonEnabled(accessibilityLabel label: String) -> Bool {
        findEnabledElement(labeled: label, in: host.view) != nil
    }
    func tapButton(accessibilityLabel label: String) -> Bool {
        guard let element = findEnabledElement(labeled: label, in: host.view) else { return false }
        if let control = element as? UIControl {
            control.sendActions(for: .primaryActionTriggered)
            return true
        }
        return element.accessibilityActivate()
    }
    func tearDown() {
        findTranscriptController()?.teardown()
        window?.isHidden = true
        window?.rootViewController = nil
    }
    private func findChild<T: UIViewController>(_ type: T.Type, in root: UIViewController) -> T? {
        if let match = root as? T { return match }
        for child in root.children {
            if let match = findChild(type, in: child) { return match }
        }
        return nil
    }
    private func findSubview<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findSubview(type, in: subview) { return match }
        }
        return nil
    }
    private func findEnabledElement(labeled label: String, in object: AnyObject) -> NSObject? {
        guard let obj = object as? NSObject else { return nil }
        if obj.accessibilityLabel == label { return (obj as? UIControl).map { $0.isEnabled ? $0 : nil } ?? obj }
        if let view = obj as? UIView, let match = firstEnabledElement(labeled: label, in: view.subviews) {
            return match
        }
        if let elements = obj.accessibilityElements, let match = firstEnabledElement(labeled: label, in: elements) {
            return match
        }
        return firstIndexedEnabledElement(labeled: label, in: obj)
    }
    private func firstEnabledElement<S: Sequence>(labeled label: String, in items: S) -> NSObject? {
        for item in items {
            if let match = findEnabledElement(labeled: label, in: item as AnyObject) { return match }
        }
        return nil
    }
    private func firstIndexedEnabledElement(labeled label: String, in obj: NSObject) -> NSObject? {
        let count = obj.accessibilityElementCount()
        guard count != NSNotFound, count > 0 else { return nil }
        for index in 0..<count {
            guard let element = obj.accessibilityElement(at: index) else { continue }
            if let match = findEnabledElement(labeled: label, in: element as AnyObject) { return match }
        }
        return nil
    }
}

@MainActor
func openVoiceChat(
    session: ChatSession, harness: StoreHarness, voiceManager: VoiceDictationManager,
    onOpenSettings: @escaping @MainActor () -> Void = {}
) async throws -> VoiceHostedChat {
    let chatView = ChatView(
        session: session, store: harness.store, diagnostics: SilentDiagnostics(),
        voiceManager: voiceManager, onOpenSettings: onOpenSettings
    )
    let host = UIHostingController(rootView: AnyView(NavigationStack { chatView }))
    let window = TranscriptTestHost.attachToWindow(
        host, frame: CGRect(x: 0, y: 0, width: 390, height: 844), makeKey: false
    )
    let hosted = VoiceHostedChat(host: host, window: window)
    let openReq = try await harness.nextRequest(method: "chat.history")
    harness.replyHistory(id: openReq.id, messages: "[]")
    try await TranscriptTestHost.waitUntil {
        hosted.findTranscriptController()?.hasMeasuredComposerInset == true && hosted.findComposerTextView() != nil
    }
    return hosted
}
