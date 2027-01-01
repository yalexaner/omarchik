import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct VoiceComposerIntegrationTests {
    @Test func pasteableTextViewAppliesOneShotSelectionAndSkipsRemountReplay() {
        var draft = "Hello world"
        var observedSelection: NSRange?
        let tracker = VoiceSelectionTokenTracker()
        let request = VoiceSelectionRequest(token: 1, selectionUTF16: NSRange(location: 6, length: 0))
        let binding = Binding(get: { draft }, set: { draft = $0 })

        let representable = PasteableTextView(
            text: binding, acceptsEdits: true, maximumImages: 8, selectionRequest: request,
            selectionTracker: tracker, onSelectionChange: { observedSelection = $0 },
            onPasteStart: { 0 }, onImages: { _, _, _, _ in }
        )

        let firstView = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 260, height: 44))
        let coordinator = representable.makeCoordinator()
        firstView.delegate = coordinator
        representable.applyConfiguration(to: firstView)
        #expect(firstView.isEditable && firstView.selectedRange == NSRange(location: 6, length: 0))
        #expect(observedSelection == nil)

        // User moves caret manually; re-applying same token must not jump caret back.
        firstView.selectedRange = NSRange(location: 2, length: 0)
        coordinator.textViewDidChangeSelection(firstView)
        #expect(observedSelection == NSRange(location: 2, length: 0))
        representable.applyConfiguration(to: firstView)
        #expect(firstView.selectedRange == NSRange(location: 2, length: 0))

        // Remounting a new UITextView with the same tracker and stale token must not replay token 1.
        let remounted = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 260, height: 44))
        remounted.text = draft
        remounted.selectedRange = NSRange(location: 0, length: 0)
        representable.applyConfiguration(to: remounted)
        #expect(remounted.selectedRange == NSRange(location: 0, length: 0))
    }

    @Test func popAndReopenEqualRevisionRetryNeverOverwritesNewerDraftText() {
        let original = UUID()
        let reopened = UUID()
        let anchor = VoiceInsertionAnchor(
            draftInstanceID: original, textRevision: 0, selectionUTF16: NSRange(location: 0, length: 5)
        )
        let resolve: (VoiceInsertionAnchor?, UUID, Int, NSRange?, Int) -> NSRange = {
            ChatComposerVoiceInsertion.resolveInsertionRange(
                anchor: $0, currentDraftInstanceID: $1, currentTextRevision: $2,
                currentSelectionUTF16: $3, currentTextLengthUTF16: $4
            )
        }

        // Matching instance + revision reuses a valid captured range (including non-empty selection).
        #expect(resolve(anchor, original, 0, NSRange(location: 11, length: 0), 11) == NSRange(location: 0, length: 5))

        // Recreated composer at revision 0 must not reuse original selection or delete selected newer text.
        let reopenedRange = resolve(anchor, reopened, 0, nil, 12)
        #expect(reopenedRange == NSRange(location: 12, length: 0))
        #expect(
            VoiceTextInsertion.insert("dictated", into: "Fresh draft.", selectionUTF16: reopenedRange).text
                == "Fresh draft. dictated")
        #expect(resolve(anchor, reopened, 0, NSRange(location: 0, length: 5), 12) == NSRange(location: 12, length: 0))

        // Edited draft: valid zero-width caret inserts at caret; highlighted newer text is preserved by appending.
        #expect(resolve(anchor, original, 1, NSRange(location: 4, length: 0), 10) == NSRange(location: 4, length: 0))
        let newerDraft = "Keep two words here"
        let selectedWordsRange = resolve(anchor, original, 1, NSRange(location: 5, length: 9), newerDraft.utf16.count)
        #expect(selectedWordsRange == NSRange(location: newerDraft.utf16.count, length: 0))
        #expect(
            VoiceTextInsertion.insert("dictated", into: newerDraft, selectionUTF16: selectedWordsRange).text
                == "Keep two words here dictated")

        // Nil anchor and invalid ranges (NSNotFound, negative, out-of-bounds, overflowing) append consistently.
        #expect(resolve(nil, original, 1, NSRange(location: 4, length: 0), 10) == NSRange(location: 4, length: 0))
        #expect(resolve(nil, original, 1, NSRange(location: 2, length: 4), 10) == NSRange(location: 10, length: 0))
        for invalid in [
            NSRange(location: NSNotFound, length: 0), NSRange(location: -1, length: 0),
            NSRange(location: 2, length: -1), NSRange(location: 50, length: 0), NSRange(location: 8, length: 5)
        ] {
            #expect(resolve(anchor, original, 1, invalid, 10) == NSRange(location: 10, length: 0))
            let badAnchor = VoiceInsertionAnchor(draftInstanceID: original, textRevision: 0, selectionUTF16: invalid)
            #expect(resolve(badAnchor, original, 0, nil, 10) == NSRange(location: 10, length: 0))
        }
    }

    @Test(.timeLimit(.minutes(1))) func uploadCompletingAfterPopCommitsOnReopenAndDeletesClip() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try makeUIHarness(harness.store.connectionVersion)
            defer { voice.cleanup() }
            let clip = try voice.makeClip(duration: 6)
            voice.recorder.nextClip = clip
            let session = ChatSession(key: "s-pop", title: "Pop")

            let controller = voiceController(for: session, voice: voice, harness: harness)
            let weakState: WeakTranscriptUIStateBox = try await {
                let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
                let box = WeakTranscriptUIStateBox(hosted.findTranscriptController()?.uiState)
                #expect(box.value != nil)
                await controller.startDictation(anchor: DictationTestHarness.makeAnchor())
                controller.finishRecordingAndTranscribe()
                try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
                hosted.tearDown()
                return box
            }()

            // Pop ChatView while upload is in flight; wait for unmount before upload finishes.
            try await TranscriptTestHost.waitUntil { weakState.value == nil }
            voice.client.resolveCall(index: 0, result: .success("Delivered after pop"))
            try await DictationTestHarness.waitUntil {
                controller.state == .readyToInsert(clip: clip, transcript: "Delivered after pop")
            }
            #expect(FileManager.default.fileExists(atPath: clip.url.path))

            // Reopen ChatView: composer explicitly commits transcript on @MainActor and deletes clip.
            let reopened = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { reopened.tearDown() }
            try await TranscriptTestHost.waitUntil {
                controller.state == .idle && reopened.findComposerTextView()?.text == "Delivered after pop"
            }
            #expect(!FileManager.default.fileExists(atPath: clip.url.path))
        }
    }

    @Test(.timeLimit(.minutes(1))) func uploadCompletingDuringSendingHoldsClipUntilSendFinishes() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try makeUIHarness(harness.store.connectionVersion)
            defer { voice.cleanup() }
            let clip = try voice.makeClip(duration: 6)
            voice.recorder.nextClip = clip
            let session = ChatSession(key: "s-sending", title: "Sending")

            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            let textView = try #require(hosted.findComposerTextView())
            let controller = voiceController(for: session, voice: voice, harness: harness)

            // Put composer into sending state while transcription completes.
            textView.text = "First turn"
            textView.delegate?.textViewDidChange?(textView)
            let sendTask = Task {
                try await harness.store.send(text: "First turn", images: [], id: UUID(), to: session.key)
            }
            let sendReq = try await harness.nextRequest(method: "chat.send")
            try await DictationTestHarness.waitUntil { harness.store.chat(session.key).sending }

            await controller.startDictation(anchor: DictationTestHarness.makeAnchor())
            controller.finishRecordingAndTranscribe()
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            voice.client.resolveCall(index: 0, result: .success("Follow-up"))
            try await DictationTestHarness.waitUntil {
                controller.state == .readyToInsert(clip: clip, transcript: "Follow-up")
            }
            try await Task.sleep(for: .milliseconds(30))
            #expect(controller.state == .readyToInsert(clip: clip, transcript: "Follow-up"))
            #expect(FileManager.default.fileExists(atPath: clip.url.path))

            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"r-send"}"#)
            _ = try await sendTask.value
            try await DictationTestHarness.waitUntil {
                controller.state == .idle
                    && hosted.findComposerTextView()?.text.contains("Follow-up") == true
            }
            #expect(!FileManager.default.fileExists(atPath: clip.url.path))
        }
    }

    @Test(.timeLimit(.minutes(1))) func twoGatewayResetIsolatesSameSessionKeyAndLateIncognitoPurges() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try makeUIHarness(harness.store.connectionVersion)
            defer { voice.cleanup() }
            harness.store.onConnectionScopeReset = { [manager = voice.manager] in
                manager.resetConnectionScope(to: $0)
            }
            harness.store.onIncognitoSessionsRecorded = { [manager = voice.manager] in
                manager.recordIncognitoSessions($0)
            }
            let clip = try voice.makeClip(duration: 8)
            voice.recorder.nextClip = clip
            let versionA = harness.store.connectionVersion
            let controllerA = voice.manager.controller(for: "same-key", connectionVersion: versionA) {
                harness.store.isIncognito("same-key")
            }
            await controllerA.startDictation(anchor: DictationTestHarness.makeAnchor())
            controllerA.finishRecordingAndTranscribe()
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }

            harness.store.resetChats()
            let versionB = harness.store.connectionVersion
            #expect(
                versionB != versionA && controllerA.state == .idle
                    && !FileManager.default.fileExists(atPath: clip.url.path))
            try await DictationTestHarness.waitUntil { voice.client.wasCancelled(index: 0) }
            voice.client.resolveCall(index: 0, result: .failure(CancellationError()))
            try await DictationTestHarness.waitUntil { voice.client.completedCallCount == 1 }
            #expect(controllerA.state == .idle)

            let clipB = try voice.makeClip(duration: 7)
            voice.recorder.nextClip = clipB
            let controllerB = voice.manager.controller(for: "same-key", connectionVersion: versionB) {
                harness.store.isIncognito("same-key")
            }
            await controllerB.startDictation(anchor: DictationTestHarness.makeAnchor())
            controllerB.finishRecordingAndTranscribe()
            try await DictationTestHarness.waitUntil { voice.client.callCount == 2 }
            await harness.store.recordIncognitoFlags([ChatSession(key: "same-key", incognito: true)])
            #expect(controllerB.state == .idle && !FileManager.default.fileExists(atPath: clipB.url.path))
            try await DictationTestHarness.waitUntil { voice.client.wasCancelled(index: 1) }
            voice.client.resolveCall(index: 1, result: .failure(CancellationError()))
            try await DictationTestHarness.waitUntil { voice.client.completedCallCount == 2 }
            #expect(voice.client.pendingContinuationCount == 0 && controllerB.state == .idle)
        }
    }

    @Test(.timeLimit(.minutes(1))) func poppingChatReleasesTranscriptUIStateWhileKeepingRetainedClip() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try makeUIHarness(harness.store.connectionVersion)
            defer { voice.cleanup() }
            let clip = try voice.makeClip(duration: 6)
            voice.recorder.nextClip = clip
            let session = ChatSession(key: "s-release", title: "Release")
            let weakState: WeakTranscriptUIStateBox = try await {
                let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
                let box = WeakTranscriptUIStateBox(hosted.findTranscriptController()?.uiState)
                #expect(box.value != nil)
                let controller = voiceController(for: session, voice: voice, harness: harness)
                await controller.startDictation(anchor: DictationTestHarness.makeAnchor())
                controller.finishRecordingAndTranscribe()
                try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
                voice.client.resolveCall(index: 0, result: .failure(VoiceTranscriptionError.network))
                try await DictationTestHarness.waitUntil { controller.state == .failed(clip: clip, error: .network) }
                hosted.tearDown()
                return box
            }()
            try await TranscriptTestHost.waitUntil { weakState.value == nil }
            let retained = voiceController(for: session, voice: voice, harness: harness)
            #expect(retained.state == .failed(clip: clip, error: .network))
            #expect(FileManager.default.fileExists(atPath: clip.url.path))
        }
    }

    @Test(.timeLimit(.minutes(1))) func activeRunStopAccessPendingImageSurvivalAndSettingsRetryFlow() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try makeUIHarness(harness.store.connectionVersion)
            defer { voice.cleanup() }
            var settingsOpened = 0
            let session = ChatSession(key: "s-flow", title: "Flow")

            let hosted = try await openVoiceChat(
                session: session, harness: harness, voiceManager: voice.manager,
                onOpenSettings: { settingsOpened += 1 }
            )
            defer { hosted.tearDown() }
            let textView = try #require(hosted.findComposerTextView())

            // Start an in-flight paste, then tap Dictate (micFocusResignToken != draftGeneration); paste survives.
            let pasteGeneration = try #require(textView.onPasteStart?())
            let controller = voiceController(for: session, voice: voice, harness: harness)
            let clip = try voice.makeClip(duration: 6)
            voice.recorder.nextClip = clip
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await DictationTestHarness.waitUntil { controller.state == .recording }
            textView.onImages?(pasteGeneration, [Self.samplePNGData()], false, 0)

            // Mid-recording assistant run exposes "Stop response" pill and triggers chat.abort.
            harness.emitChat(session: session.key, runId: "r-mid", seq: 1, state: "delta", deltaText: "Working…")
            try await DictationTestHarness.waitUntil { hosted.isButtonEnabled(accessibilityLabel: "Stop response") }
            #expect(hosted.tapButton(accessibilityLabel: "Stop response"))
            let abortReq = try await harness.nextRequest(method: "chat.abort")
            harness.replyJSON(id: abortReq.id, payload: #"{"ok":true,"aborted":true}"#)
            harness.emitChat(session: session.key, runId: "r-mid", seq: 2, state: "aborted")

            // Unauthorized 400/401 failure offers Settings shortcut, saving new key + tapping Retry succeeds.
            controller.finishRecordingAndTranscribe()
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            voice.client.resolveCall(index: 0, result: .failure(VoiceTranscriptionError.unauthorized))
            try await DictationTestHarness.waitUntil { hosted.isButtonEnabled(accessibilityLabel: "Settings") }
            #expect(hosted.tapButton(accessibilityLabel: "Settings"))
            #expect(settingsOpened == 1)

            try voice.preferences.saveAPIKey("REDACTED_FIXED_KEY")
            #expect(hosted.tapButton(accessibilityLabel: "Retry"))
            try await DictationTestHarness.waitUntil { voice.client.callCount == 2 }
            #expect(voice.client.recordedKeys.last == "REDACTED_FIXED_KEY")
            voice.client.resolveCall(index: 1, result: .success("Retry succeeded"))
            try await DictationTestHarness.waitUntil {
                controller.state == .idle && hosted.findComposerTextView()?.text == "Retry succeeded"
            }
            try await DictationTestHarness.waitUntil { hosted.isButtonEnabled(accessibilityLabel: "Send") }
            #expect(hosted.tapButton(accessibilityLabel: "Send"))
            let sendReq = try await harness.nextRequest(method: "chat.send")
            let sentTurn = try #require(harness.store.chat(session.key).localTurns.last)
            #expect(sentTurn.text == "Retry succeeded" && sentTurn.imagePreviews.count == 1)
            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"r-sent"}"#)
        }
    }

    @Test(.timeLimit(.minutes(1))) func discardedDictationClearsStaleSelectionOnSecondDictation() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try makeUIHarness(harness.store.connectionVersion)
            defer { voice.cleanup() }
            let session = ChatSession(key: "s-discard-sel", title: "Discard")
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            let firstView = try #require(hosted.findComposerTextView())
            let controller = voiceController(for: session, voice: voice, harness: harness)

            firstView.text = "Hello world"
            firstView.delegate?.textViewDidChange?(firstView)
            firstView.selectedRange = NSRange(location: 0, length: 5)
            firstView.delegate?.textViewDidChangeSelection?(firstView)
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await DictationTestHarness.waitUntil { controller.state == .recording }
            #expect(controller.insertionAnchor?.selectionUTF16 == NSRange(location: 0, length: 5))
            try await TranscriptTestHost.waitUntil { hosted.findComposerTextView() == nil }

            voice.recorder.elapsed = 2
            controller.requestDiscard()
            try await TranscriptTestHost.waitUntil {
                controller.state == .idle && hosted.findComposerTextView().map { $0 !== firstView } == true
            }
            let remounted = try #require(hosted.findComposerTextView())
            #expect(remounted.selectedRange.length == 0)
            let expectedCaret = remounted.selectedRange

            voice.recorder.nextClip = try voice.makeClip(duration: 3)
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await DictationTestHarness.waitUntil { controller.state == .recording }
            #expect(controller.insertionAnchor?.selectionUTF16 == expectedCaret)
            controller.finishRecordingAndTranscribe()
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            voice.client.resolveCall(index: 0, result: .success("dictated"))
            try await TranscriptTestHost.waitUntil {
                controller.state == .idle && hosted.findComposerTextView()?.text == "Hello world dictated"
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func retryWithUnchangedDraftStillReplacesOriginalSelection() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try makeUIHarness(harness.store.connectionVersion)
            defer { voice.cleanup() }
            let session = ChatSession(key: "s-retry-sel", title: "Retry")
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            let textView = try #require(hosted.findComposerTextView())
            let controller = voiceController(for: session, voice: voice, harness: harness)

            textView.text = "Hello world"
            textView.delegate?.textViewDidChange?(textView)
            textView.selectedRange = NSRange(location: 0, length: 5)
            textView.delegate?.textViewDidChangeSelection?(textView)
            voice.recorder.nextClip = try voice.makeClip(duration: 6)
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await DictationTestHarness.waitUntil { controller.state == .recording }
            controller.finishRecordingAndTranscribe()
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            voice.client.resolveCall(index: 0, result: .failure(VoiceTranscriptionError.network))
            try await TranscriptTestHost.waitUntil { hosted.isButtonEnabled(accessibilityLabel: "Retry") }
            #expect(hosted.tapButton(accessibilityLabel: "Retry"))
            try await DictationTestHarness.waitUntil { voice.client.callCount == 2 }
            voice.client.resolveCall(index: 1, result: .success("dictated"))
            try await TranscriptTestHost.waitUntil {
                controller.state == .idle && hosted.findComposerTextView()?.text == "dictated world"
            }
        }
    }

    private static func samplePNGData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData {
            UIColor.systemBlue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    private func makeUIHarness(_ version: UUID) throws -> DictationTestHarness {
        try DictationTestHarness(permission: .granted, gatedUpload: true, connectionVersion: version)
    }

    private func voiceController(
        for session: ChatSession, voice: DictationTestHarness, harness: StoreHarness
    ) -> VoiceDictationController {
        voice.manager.controller(for: session.key, connectionVersion: harness.store.connectionVersion) { false }
    }
}
