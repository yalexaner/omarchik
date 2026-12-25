import Foundation
import SwiftUI
import Synchronization
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct ChatComposerPresentationTests {
    @Test func composerMountCoversColdOfflineGraceAndNonEmptyDrafts() {
        #expect(ChatComposerPresentation(connectionState: .disconnected).shouldShowComposer == false)
        #expect(ChatComposerPresentation(connectionState: .connecting).shouldShowComposer == false)
        #expect(
            ChatComposerPresentation(connectionState: .connecting, reconnectGraceActive: true).shouldShowComposer
                == true
        )
        #expect(ChatComposerPresentation(connectionState: .disconnected, text: "Draft").shouldShowComposer == true)
        #expect(ChatComposerPresentation(connectionState: .disconnected, imageCount: 1).shouldShowComposer == true)
    }

    @Test func sendAndStopAreGatedOnConnectedNotProbingAndPendingDraftOps() {
        let ready = ChatComposerPresentation(connectionState: .connected, text: "Hi")
        #expect(ready.canSend() == true)
        #expect(ready.canStop() == true)
        #expect(ready.canSend(pendingPastes: 1) == false)
        #expect(ready.canSend(importing: true) == false)
        #expect(ready.canSend(sending: true) == false)

        let probing = ChatComposerPresentation(connectionState: .connected, isProbing: true, text: "Hi")
        #expect(probing.canSend() == false)
        #expect(probing.canStop() == false)

        let offline = ChatComposerPresentation(connectionState: .connecting, text: "Hi")
        #expect(offline.canSend() == false)
        #expect(offline.canStop() == false)
    }

    @Test func whitespaceDraftStaysMountedButOnlyAnAttachmentMakesItSendable() {
        let offline = ChatComposerPresentation(connectionState: .disconnected, text: " \t\n")
        #expect(offline.shouldShowComposer)
        #expect(!offline.canSend())
        let whitespace = ChatComposerPresentation(connectionState: .connected, text: " \t\n")
        #expect(!whitespace.canSend())
        let imageOnly = ChatComposerPresentation(connectionState: .connected, imageCount: 1)
        #expect(imageOnly.canSend())
    }

    @Test func statusPillKeepsLabelsCompactAndConsistent() {
        #expect(ConnectionStatusPill.displayText(for: .hidden) == nil)
        #expect(ConnectionStatusPill.displayText(for: .reconnecting) == "Reconnecting…")
        #expect(ConnectionStatusPill.displayText(for: .offline("Connecting")) == "Connecting…")
        #expect(ConnectionStatusPill.displayText(for: .offline("Pairing Pending")) == "Pairing")
        #expect(ConnectionStatusPill.displayText(for: .offline("Disconnected")) == "Offline")
        #expect(
            ConnectionStatusPill.displayText(
                for: .offline("A very long server error description that must not overflow the toolbar")
            ) == "Offline"
        )
    }

    @MainActor
    @Test func pasteableTextViewKeepsEditableAndBlocksMutationsWhenSending() {
        var draft = "Hello"
        var pasteStarts = 0
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let makeRepresentable: (Bool) -> PasteableTextView = { acceptsEdits in
            PasteableTextView(
                text: binding,
                acceptsEdits: acceptsEdits,
                maximumImages: 8,
                onPasteStart: {
                    pasteStarts += 1
                    return 0
                },
                onImages: { _, _, _, _ in }
            )
        }

        let view = ImagePasteTextView()
        let locked = makeRepresentable(false)
        let coordinator = locked.makeCoordinator()
        view.delegate = coordinator
        locked.applyConfiguration(to: view)

        #expect(view.isEditable == true && view.acceptsEdits == false && view.text == "Hello")
        #expect(!coordinator.textView(view, shouldChangeTextIn: NSRange(location: 5, length: 0), replacementText: "!"))
        #expect(!view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        #expect(!view.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))
        #expect(!view.canPerformAction(#selector(UIResponderStandardEditActions.delete(_:)), withSender: nil))

        view.selectedRange = NSRange(location: 0, length: 5)
        view.cut(nil)
        view.delete(nil)
        view.paste(nil)
        #expect(view.text == "Hello" && draft == "Hello" && pasteStarts == 0)

        // Non-keyboard mutations (undo, Writing Tools) are reverted back to parent.text when !acceptsEdits.
        view.text = "Mutated"
        coordinator.textViewDidChange(view)
        #expect(view.text == "Hello" && draft == "Hello")

        // Re-enabling acceptsEdits restores normal editing and paste availability.
        let unlocked = makeRepresentable(true)
        coordinator.parent = unlocked
        unlocked.applyConfiguration(to: view)
        #expect(view.isEditable == true && view.acceptsEdits == true)
        #expect(coordinator.textView(view, shouldChangeTextIn: NSRange(location: 5, length: 0), replacementText: "!"))
        #expect(view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        view.text = "Hello!"
        coordinator.textViewDidChange(view)
        #expect(draft == "Hello!")
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func backgroundCancelsRunningGraceTaskWhileKeepingGracePaused() async throws {
        let gates = Mutex<[CheckedContinuation<Void, any Error>]>([])
        let suite = "omarchik.composer.grace.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let cacheRoot = FileManager.default.temporaryDirectory.appending(path: "omarchik-cgrace-\(UUID().uuidString)")
        let client = GatewayClient(credentials: TestCredentials()) { _ in ProbeSocket() }
        let store = ChatStore(
            gateway: client, diagnostics: SilentDiagnostics(), cache: OfflineChatCache(root: cacheRoot),
            defaults: defaults, reconnectGraceDuration: .seconds(5),
            graceSleeper: { _ in
                try await withCheckedThrowingContinuation { cont in
                    gates.withLock { $0.append(cont) }
                }
            }
        )
        defer {
            await client.stop()
            let pending = gates.withLock { list -> [CheckedContinuation<Void, any Error>] in
                defer { list.removeAll() }
                return list
            }
            for waiter in pending { waiter.resume(throwing: CancellationError()) }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
        }
        store.setConnectionState(.connecting, policy: .fallback)
        store.startReconnectGrace()
        let firstTask = try #require(store.graceTask)
        while gates.withLock({ $0.count }) < 1 { try await Task.sleep(for: .milliseconds(5)) }

        // Backgrounding cancels the running timer while keeping grace active; old sleeper cannot expire grace.
        await store.sceneChanged(isActive: false).value
        #expect(!store.isSceneActive && store.reconnectGraceActive && store.graceTask == nil)
        gates.withLock { $0.removeFirst() }.resume()
        await firstTask.value
        #expect(store.reconnectGraceActive)

        // Foregrounding spawns a fresh grace countdown that expires cleanly when it finishes.
        await store.sceneChanged(isActive: true).value
        let secondTask = try #require(store.graceTask)
        while gates.withLock({ $0.count }) < 1 { try await Task.sleep(for: .milliseconds(5)) }
        gates.withLock { $0.removeFirst() }.resume()
        await secondTask.value
        #expect(!store.reconnectGraceActive)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func scheduleApplyCoalescesUpdatesAndCancelsOnDirectApplyOrTeardown() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeTranscriptController(state: state)
        defer { tearDown(controller, window: window) }

        var chat1 = Chat()
        chat1.hasCompletedInitialLoad = true
        chat1.messages = [ChatMessage(role: "user", id: "u1", content: [.text("First")])]
        var chat2 = chat1
        chat2.messages.append(ChatMessage(role: "assistant", id: "a1", content: [.text("Second")], runId: "r1"))

        controller.scheduleApply(makeTranscriptConfig(scope: "c1::s1", state: state, chat: chat1))
        controller.scheduleApply(makeTranscriptConfig(scope: "c1::s1", state: state, chat: chat2))
        #expect(controller.scheduledApplyTask != nil && controller.lastScopeKey.isEmpty)
        #expect(!controller.isApplyingSnapshot)
        try await awaitSettled(controller)
        #expect(controller.scheduledApplyTask == nil && controller.lastScopeKey == "c1::s1")
        #expect(controller.lastItemIDs.count == 2 && controller.snapshotGeneration == 1)

        // Direct apply cancels any pending scheduled apply so stale config never runs.
        controller.scheduleApply(makeTranscriptConfig(scope: "c1::stale", state: state, chat: chat1))
        let cancelledByApply = try #require(controller.scheduledApplyTask)
        controller.apply(makeTranscriptConfig(scope: "c1::direct", state: state, chat: chat2))
        #expect(cancelledByApply.isCancelled && controller.scheduledApplyTask == nil)
        await cancelledByApply.value
        try await awaitSettled(controller)
        #expect(controller.lastScopeKey == "c1::direct")

        // Teardown cancels any pending scheduled apply.
        controller.scheduleApply(makeTranscriptConfig(scope: "c1::after-teardown", state: state, chat: chat1))
        let cancelledByTeardown = try #require(controller.scheduledApplyTask)
        controller.teardown()
        #expect(cancelledByTeardown.isCancelled && controller.scheduledApplyTask == nil)
        #expect(controller.scheduledConfig == nil)
        await cancelledByTeardown.value
        #expect(controller.lastScopeKey == "c1::direct")
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func emptyChatReconnectRefreshSuppressesLoadingFlickerUntilError() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeTranscriptController(state: state)
        defer { tearDown(controller, window: window) }

        // Initial load of an empty chat shows empty loading state.
        var chat = Chat()
        chat.loading = true
        chat.hasCompletedInitialLoad = false
        controller.apply(makeTranscriptConfig(scope: "c1::empty", state: state, chat: chat))
        try await awaitSettled(controller)
        #expect(controller.lastShowsEmptyLoading == true && controller.snapshotGeneration == 1)

        // Initial load settles on empty state.
        chat.loading = false
        chat.hasCompletedInitialLoad = true
        controller.apply(makeTranscriptConfig(scope: "c1::empty", state: state, chat: chat))
        try await awaitSettled(controller)
        #expect(controller.lastShowsEmptyLoading == false)

        // Reconnect refresh of an already-loaded empty chat suppresses loading flicker and snapshot churn.
        chat.loading = true
        controller.apply(makeTranscriptConfig(scope: "c1::empty", state: state, chat: chat))
        #expect(!controller.isApplyingSnapshot && controller.lastIsLoading && !controller.lastShowsEmptyLoading)

        // Retrying after a history error still shows the empty loading spinner.
        chat.loading = false
        chat.historyError = "Timeout"
        controller.apply(makeTranscriptConfig(scope: "c1::empty", state: state, chat: chat))
        try await awaitSettled(controller)
        #expect(!controller.lastShowsEmptyLoading && controller.lastHistoryError == "Timeout")

        chat.loading = true
        controller.apply(makeTranscriptConfig(scope: "c1::empty", state: state, chat: chat))
        #expect(controller.isApplyingSnapshot && controller.lastShowsEmptyLoading)
        try await awaitSettled(controller)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func spacerSnapshotDrainPrefersScheduledConfigOverPendingConfig() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeTranscriptController(state: state)
        defer { tearDown(controller, window: window) }

        var initial = Chat()
        initial.hasCompletedInitialLoad = true
        initial.messages = [ChatMessage(role: "user", id: "u1", content: [.text("One")])]
        var older = initial
        older.messages.append(ChatMessage(role: "assistant", id: "a1", content: [.text("Two")], runId: "r1"))
        var newer = older
        newer.messages.append(ChatMessage(role: "user", id: "u2", content: [.text("Three")]))
        var otherScope = Chat()
        otherScope.hasCompletedInitialLoad = true
        otherScope.messages = [ChatMessage(role: "user", id: "o1", content: [.text("Other")])]

        controller.apply(makeTranscriptConfig(scope: "c1::s1", state: state, chat: initial))
        try await awaitSettled(controller)
        #expect(controller.lastItemIDs.count == 1)

        // Same-scope newer scheduleApply behind pendingConfig preserves completion and applies newer.
        var sawSameScopeCompletion = false
        var sawScheduledDuringCompletion = false
        controller.applySpacerSnapshot(height: 120) {
            sawSameScopeCompletion = true
            sawScheduledDuringCompletion = controller.scheduledConfig != nil
        }
        #expect(controller.isApplyingSnapshot)
        controller.apply(makeTranscriptConfig(scope: "c1::s1", state: state, chat: older))
        let sameScopeHold = Task { @MainActor in _ = try? await Task.sleep(for: .seconds(30)) }
        defer { sameScopeHold.cancel() }
        controller.scheduledApplyTask = sameScopeHold
        controller.scheduleApply(makeTranscriptConfig(scope: "c1::s1", state: state, chat: newer))
        try await awaitSettled(controller)
        #expect(sawSameScopeCompletion && sawScheduledDuringCompletion)
        #expect(sameScopeHold.isCancelled && controller.lastScopeKey == "c1::s1" && controller.lastItemIDs.count == 3)

        // Cross-scope newer scheduleApply behind same-scope pendingConfig aborts completion and switches scope.
        var sawCrossScopeCompletion = false
        controller.applySpacerSnapshot(height: 0) { sawCrossScopeCompletion = true }
        #expect(controller.isApplyingSnapshot)
        controller.apply(makeTranscriptConfig(scope: "c1::s1", state: state, chat: older))
        let crossScopeHold = Task { @MainActor in _ = try? await Task.sleep(for: .seconds(30)) }
        defer { crossScopeHold.cancel() }
        controller.scheduledApplyTask = crossScopeHold
        controller.scheduleApply(makeTranscriptConfig(scope: "c1::s2", state: state, chat: otherScope))
        try await awaitSettled(controller)
        #expect(!sawCrossScopeCompletion && crossScopeHold.isCancelled)
        #expect(controller.lastScopeKey == "c1::s2" && controller.lastItemIDs.count == 1)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func viewDidLoadDropsStalePendingConfigWhenScheduledConfigExists() async throws {
        var older = Chat()
        older.hasCompletedInitialLoad = true
        older.messages = [ChatMessage(role: "user", id: "u1", content: [.text("One")])]
        var newer = older
        newer.messages.append(ChatMessage(role: "assistant", id: "a1", content: [.text("Two")], runId: "r1"))

        let unloaded = ChatTranscriptViewController(uiState: ChatTranscriptUIState())
        defer { unloaded.teardown() }
        unloaded.apply(makeTranscriptConfig(scope: "c1::stale", state: unloaded.uiState, chat: older))
        unloaded.scheduleApply(makeTranscriptConfig(scope: "c1::fresh", state: unloaded.uiState, chat: newer))
        let loadTask = try #require(unloaded.scheduledApplyTask)
        unloaded.loadViewIfNeeded()
        #expect(unloaded.pendingConfig == nil && unloaded.scheduledConfig != nil && !loadTask.isCancelled)
        try await awaitSettled(unloaded)
        #expect(unloaded.lastScopeKey == "c1::fresh" && unloaded.lastItemIDs.count == 2)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func dragBeforeScheduledApplyCancelsPreDragJumpAndSendIntent() async throws {
        let state = ChatTranscriptUIState()
        let (controller, window) = makeTranscriptController(state: state)
        defer { tearDown(controller, window: window) }
        let listView = try #require(controller.collectionView)

        var chat = Chat(messages: [ChatMessage(role: "user", id: "u1", content: [.text("First")])])
        chat.hasCompletedInitialLoad = true
        controller.apply(makeTranscriptConfig(scope: "c1::s1", state: state, chat: chat))
        try await awaitSettled(controller)

        // Pre-drag jump scheduled via scheduleApply is cancelled when dragging begins before task runs.
        controller.scheduleApply(makeTranscriptConfig(scope: "c1::s1", state: state, chat: chat, jumpNonce: 1))
        #expect(controller.pendingJump?.nonce == 1)
        controller.scrollViewWillBeginDragging(listView)
        #expect(controller.pendingJump == nil)
        try await awaitSettled(controller)
        #expect(controller.scrollState.operation == .idle)

        // Pre-drag send intent scheduled via scheduleApply is cancelled and consumed before task runs.
        var consumed: [UUID] = []
        let turn2 = LocalUserTurn(draftID: "d2", text: "Second", imagePreviews: [])
        chat.upsertLocalTurn(turn2)
        let intent = LocalSendIntent(
            sessionKey: "s1", attemptID: turn2.attemptID, draftID: "d2", userPresentationID: turn2.presentationID
        )
        let sendConfig = makeTranscriptConfig(
            scope: "c1::s1", state: state, chat: chat, jumpNonce: 1, intent: intent, onConsume: { consumed.append($0) }
        )
        controller.scheduleApply(sendConfig)
        #expect(controller.queuedSendIntent?.intent.attemptID == intent.attemptID)
        controller.scrollViewWillBeginDragging(listView)
        #expect(controller.queuedSendIntent == nil && controller.lastConsumedSendAttemptID == intent.attemptID)
        try await awaitSettled(controller)
        #expect(consumed == [intent.attemptID] && controller.scrollState.operation == .idle)
    }

    @MainActor
    private func makeTranscriptConfig(
        scope: String, state: ChatTranscriptUIState, chat: Chat,
        jumpNonce: Int = 0, intent: LocalSendIntent? = nil, onConsume: @escaping (UUID) -> Void = { _ in }
    ) -> ChatTranscriptCollectionView {
        ChatTranscriptCollectionView(
            scopeKey: scope, chat: chat, isConnected: true,
            hasMeasuredComposerInset: true, composerInset: 60,
            jumpToBottomNonce: jumpNonce, pendingLocalSendIntent: intent, reduceMotion: true, uiState: state,
            loadImage: { _, _, _ in Data() }, onOpenImage: { _ in }, onLoadEarlier: {},
            onRefresh: {}, onConsumeLocalSendIntent: onConsume, onReturnButtonVisibilityChange: { _ in }
        )
    }

    @MainActor
    private func makeTranscriptController(
        state: ChatTranscriptUIState
    ) -> (ChatTranscriptViewController, UIWindow?) {
        let controller = ChatTranscriptViewController(uiState: state)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
            window.rootViewController = controller
            window.isHidden = false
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
    private func awaitSettled(_ controller: ChatTranscriptViewController) async throws {
        for _ in 0..<80 {
            let idle = !controller.isApplyingSnapshot && controller.scrollState.operation == .idle
            if idle, controller.pendingConfig == nil, controller.scheduledApplyTask == nil { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out awaiting settled transcript")
        throw GatewayError.timedOut
    }
}
