import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct VoiceTranscribeAndSendTests {
    @Test(.timeLimit(.minutes(1)))
    func transcribeAndSendHappyPathAndPreAcceptanceFailureRestoreMergedDraftWithoutAudio() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try DictationTestHarness(
                permission: .granted, gatedUpload: true, connectionVersion: harness.store.connectionVersion
            )
            defer { voice.cleanup() }
            let session = ChatSession(key: "s-voice-send", title: "Voice Send")
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            let textView = try #require(hosted.findComposerTextView())
            let controller = voice.manager.controller(
                for: session.key, connectionVersion: harness.store.connectionVersion
            ) { false }

            // Pre-existing draft text + attached image merge with transcribed speech and auto-send.
            textView.text = "Check this:"
            textView.delegate?.textViewDidChange?(textView)
            let pasteGen = try #require(textView.onPasteStart?())
            textView.onImages?(pasteGen, [Self.samplePNGData()], false, 0)

            let clip = try voice.makeClip(duration: 6)
            voice.recorder.nextClip = clip
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await TranscriptTestHost.waitUntil {
                controller.state == .recording
                    && findButton(labeled: "Transcribe recording", in: hosted.host.view) != nil
            }

            let finishButton = try #require(findButton(labeled: "Transcribe recording", in: hosted.host.view))
            let menuAction = try #require(finishButton.menu?.children.first as? UIAction)
            #expect(menuAction.title == "Transcribe & Send" && !menuAction.attributes.contains(.disabled))
            #expect(finishButton.accessibilityCustomActions?.first?.name == "Transcribe & Send")

            // Invoke via VoiceOver custom action (same live-revalidated path as UIAction).
            #expect(
                finishButton.accessibilityCustomActions?.first?.actionHandler?(
                    try #require(finishButton.accessibilityCustomActions?.first)
                ) == true)
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            #expect(controller.hasPendingAutoSend)

            // Resolve upload -> merges transcript, deletes .m4a, dispatches chat.send, clears composer.
            voice.client.resolveCall(index: 0, result: .success("why did probe timeout"))
            let sendReq = try await harness.nextRequest(method: "chat.send")
            #expect(!FileManager.default.fileExists(atPath: clip.url.path))
            #expect(controller.state == .idle && !controller.hasPendingAutoSend)
            let sentTurn = try #require(harness.store.chat(session.key).localTurns.last)
            #expect(sentTurn.text == "Check this: why did probe timeout" && sentTurn.draftImages.count == 1)

            // Pre-acceptance rejection restores the full merged draft + image while .m4a remains deleted.
            harness.replyError(id: sendReq.id, code: "REJECTED")
            try await TranscriptTestHost.waitUntil {
                !harness.store.chat(session.key).sending
                    && hosted.findComposerTextView()?.text == "Check this: why did probe timeout"
            }
            #expect(!FileManager.default.fileExists(atPath: clip.url.path))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func shortUploadCancelDisarmsAutoSendBeforeNextNormalCheckmark() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try DictationTestHarness(
                permission: .granted, gatedUpload: true, connectionVersion: harness.store.connectionVersion
            )
            defer { voice.cleanup() }
            let session = ChatSession(key: "s-cancel-disarm", title: "Cancel")
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            let controller = voice.manager.controller(
                for: session.key, connectionVersion: harness.store.connectionVersion
            ) { false }

            let shortClip = try voice.makeClip(duration: 3.5)
            voice.recorder.nextClip = shortClip
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await TranscriptTestHost.waitUntil {
                controller.state == .recording
                    && findButton(labeled: "Transcribe recording", in: hosted.host.view) != nil
                    && !hosted.isButtonEnabled(accessibilityLabel: "Dictate")
            }
            controller.finishRecordingAndTranscribe(autoSend: true)
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            #expect(controller.hasPendingAutoSend)

            // Cancel < 5 s upload -> deletes file, returns to .idle, clears autoSendAttemptID.
            controller.requestDiscard()
            #expect(controller.state == .idle && !controller.hasPendingAutoSend)
            voice.client.resolveCall(index: 0, result: .failure(CancellationError()))
            try await TranscriptTestHost.waitUntil {
                voice.client.completedCallCount == 1 && hosted.isButtonEnabled(accessibilityLabel: "Dictate")
            }

            // Second recording finished with normal checkmark inserts into draft with ZERO chat.send.
            let secondClip = try voice.makeClip(duration: 4.0)
            voice.recorder.nextClip = secondClip
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await DictationTestHarness.waitUntil { controller.state == .recording }
            controller.finishRecordingAndTranscribe(autoSend: false)
            try await DictationTestHarness.waitUntil { voice.client.callCount == 2 }
            #expect(!controller.hasPendingAutoSend)
            voice.client.resolveCall(index: 1, result: .success("Draft only"))
            try await TranscriptTestHost.waitUntil {
                controller.state == .idle && hosted.findComposerTextView()?.text == "Draft only"
            }
            #expect(harness.store.chat(session.key).localTurns.isEmpty && !harness.store.chat(session.key).sending)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func delayedUploadAcrossBackAndBackgroundDisarmsAutoSendAndInsertsDraft() async throws {
        // 1) Back navigation (handleViewDisappear) disarms auto-send while keeping upload/draft recovery.
        try await StoreHarness.withConnected { harness in
            let voice = try DictationTestHarness(
                permission: .granted, gatedUpload: true, connectionVersion: harness.store.connectionVersion
            )
            defer { voice.cleanup() }
            let session = ChatSession(key: "s-back-disarm", title: "Back")
            let controller = voice.manager.controller(
                for: session.key, connectionVersion: harness.store.connectionVersion
            ) { false }
            let clip = try voice.makeClip(duration: 6)
            voice.recorder.nextClip = clip

            let weakState: WeakTranscriptUIStateBox = try await {
                let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
                let box = WeakTranscriptUIStateBox(hosted.findTranscriptController()?.uiState)
                await controller.startDictation(anchor: DictationTestHarness.makeAnchor())
                controller.finishRecordingAndTranscribe(autoSend: true)
                try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
                #expect(controller.hasPendingAutoSend)
                hosted.tearDown()
                return box
            }()
            try await TranscriptTestHost.waitUntil { weakState.value == nil }
            #expect(!controller.hasPendingAutoSend)
            voice.client.resolveCall(index: 0, result: .success("Recovered after back"))
            try await DictationTestHarness.waitUntil {
                controller.state == .readyToInsert(clip: clip, transcript: "Recovered after back")
            }

            let reopened = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { reopened.tearDown() }
            try await TranscriptTestHost.waitUntil {
                controller.state == .idle && reopened.findComposerTextView()?.text == "Recovered after back"
            }
            #expect(!FileManager.default.fileExists(atPath: clip.url.path))
            #expect(harness.store.chat(session.key).localTurns.isEmpty && !harness.store.chat(session.key).sending)
        }

        // 2) Scene background (handleSceneBackground) also disarms auto-send while keeping upload intact.
        let bgHarness = try DictationTestHarness(permission: .granted, gatedUpload: true)
        defer { bgHarness.cleanup() }
        let bgClip = try bgHarness.makeClip(duration: 6)
        bgHarness.recorder.nextClip = bgClip
        await bgHarness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        bgHarness.controller.finishRecordingAndTranscribe(autoSend: true)
        try await DictationTestHarness.waitUntil { bgHarness.client.callCount == 1 }
        #expect(bgHarness.controller.hasPendingAutoSend)
        bgHarness.controller.handleSceneBackground()
        #expect(!bgHarness.controller.hasPendingAutoSend)
        bgHarness.client.resolveCall(index: 0, result: .success("Recovered after background"))
        try await DictationTestHarness.waitUntil {
            bgHarness.controller.state == .readyToInsert(clip: bgClip, transcript: "Recovered after background")
        }
        #expect(!bgHarness.controller.consumeAutoSendIntentForReadyTranscript())
    }

    @Test(.timeLimit(.minutes(1)))
    func blockedHandoffDuringSendingDisarmsAutoSendOnFirstReadyObservation() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try DictationTestHarness(
                permission: .granted, gatedUpload: true, connectionVersion: harness.store.connectionVersion
            )
            defer { voice.cleanup() }
            let session = ChatSession(key: "s-blocked-handoff", title: "Blocked")
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            let controller = voice.manager.controller(
                for: session.key, connectionVersion: harness.store.connectionVersion
            ) { false }

            let sendTask = Task {
                try await harness.store.send(text: "Earlier turn", images: [], id: UUID(), to: session.key)
            }
            let sendReq = try await harness.nextRequest(method: "chat.send")
            try await DictationTestHarness.waitUntil { harness.store.chat(session.key).sending }

            let clip = try voice.makeClip(duration: 6)
            voice.recorder.nextClip = clip
            await controller.startDictation(anchor: DictationTestHarness.makeAnchor())
            controller.finishRecordingAndTranscribe(autoSend: true)
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            #expect(controller.hasPendingAutoSend)

            // Upload completes while chat.sending == true -> auto-send is disarmed on first .readyToInsert observation.
            voice.client.resolveCall(index: 0, result: .success("Insert only after send"))
            try await TranscriptTestHost.waitUntil {
                controller.state == .readyToInsert(clip: clip, transcript: "Insert only after send")
                    && !controller.hasPendingAutoSend
            }

            // Earlier send completes -> transcript inserts into composer with ZERO second chat.send.
            harness.replyJSON(id: sendReq.id, payload: #"{"runId":"r-earlier"}"#)
            _ = try await sendTask.value
            try await TranscriptTestHost.waitUntil {
                controller.state == .idle
                    && hosted.findComposerTextView()?.text == "Insert only after send"
            }
            #expect(harness.store.chat(session.key).localTurns.count == 1)
            #expect(!harness.store.chat(session.key).sending)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func failedTranscriptionAndTooShortRecordingDisarmAutoSend() async throws {
        let harness = try DictationTestHarness(permission: .granted, gatedUpload: true)
        defer { harness.cleanup() }
        let clip = try harness.makeClip(duration: 6)
        harness.recorder.nextClip = clip
        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.controller.finishRecordingAndTranscribe(autoSend: true)
        try await DictationTestHarness.waitUntil { harness.client.callCount == 1 }
        harness.client.resolveCall(index: 0, result: .failure(VoiceTranscriptionError.network))
        try await DictationTestHarness.waitUntil { harness.controller.state == .failed(clip: clip, error: .network) }
        #expect(!harness.controller.hasPendingAutoSend)
        harness.controller.retryTranscription()
        try await DictationTestHarness.waitUntil { harness.client.callCount == 2 }
        #expect(!harness.controller.hasPendingAutoSend)
        harness.client.resolveCall(index: 1, result: .success("Retried text"))
        try await DictationTestHarness.waitUntil {
            harness.controller.state == .readyToInsert(clip: clip, transcript: "Retried text")
        }
        #expect(!harness.controller.consumeAutoSendIntentForReadyTranscript())
        harness.controller.confirmInsertionCommitted()

        harness.recorder.stopError = VoiceRecorderError.recordingTooShort
        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.controller.finishRecordingAndTranscribe(autoSend: true)
        #expect(harness.controller.state == .idle && !harness.controller.hasPendingAutoSend)
    }

    @Test(.timeLimit(.minutes(1)))
    func recordingBarFinishMenuRevalidatesLiveGateAndShowsSingleSpinner() async throws {
        try await StoreHarness.withConnected { storeHarness in
            let voice = try DictationTestHarness(
                permission: .granted, gatedUpload: true, connectionVersion: storeHarness.store.connectionVersion
            )
            defer { voice.cleanup() }
            let session = ChatSession(key: "s-menu-gate", title: "Gate")
            let hosted = try await openVoiceChat(session: session, harness: storeHarness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            let controller = voice.manager.controller(
                for: session.key, connectionVersion: storeHarness.store.connectionVersion
            ) { false }

            let pausedClip = try voice.makeClip(duration: 6)
            voice.recorder.nextClip = pausedClip
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await DictationTestHarness.waitUntil { controller.state == .recording }
            voice.recorder.emit(.interruptedFinalized(pausedClip))
            try await DictationTestHarness.waitUntil { controller.state == .pausedCaptured(clip: pausedClip) }

            let transcript = try #require(hosted.findTranscriptController())
            let composerSpinners = {
                countSubviews(ofType: UIActivityIndicatorView.self, in: hosted.host.view, excluding: transcript.view)
            }
            storeHarness.emitChat(session: session.key, runId: "r-busy", seq: 1, state: "delta", deltaText: "Busy")
            try await TranscriptTestHost.waitUntil {
                guard let btn = findButton(labeled: "Transcribe recording", in: hosted.host.view),
                    let item = btn.menu?.children.first as? UIAction
                else { return false }
                return btn.isEnabled && item.attributes.contains(.disabled)
            }
            #expect(composerSpinners() == 0)

            #expect(hosted.tapButton(accessibilityLabel: "Transcribe recording"))
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            try await TranscriptTestHost.waitUntil {
                guard let btn = findButton(labeled: "Transcribe recording", in: hosted.host.view) else { return false }
                return !btn.isEnabled && btn.menu == nil && composerSpinners() == 1
            }
            try await TranscriptTestHost.awaitSettled(transcript, includePassiveFlush: true)
            #expect(composerSpinners() == 1)
            voice.client.resolveCall(index: 0, result: .failure(CancellationError()))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func restoringUnsentDraftDuringTranscribeAndSendDisarmsAutoSendAndMergesEditableDraft() async throws {
        try await StoreHarness.withConnected { harness in
            let voice = try DictationTestHarness(
                permission: .granted, gatedUpload: true, connectionVersion: harness.store.connectionVersion
            )
            defer { voice.cleanup() }
            let session = ChatSession(key: "s-restore-disarm", title: "Restore Disarm")
            let hosted = try await openVoiceChat(session: session, harness: harness, voiceManager: voice.manager)
            defer { hosted.tearDown() }
            let controller = voice.manager.controller(
                for: session.key, connectionVersion: harness.store.connectionVersion
            ) { false }

            try await seedSecondDraftAndUnsentRecovery(in: hosted, sessionKey: session.key, harness: harness)
            voice.recorder.nextClip = try voice.makeClip(duration: 6)
            #expect(hosted.tapButton(accessibilityLabel: "Dictate"))
            try await TranscriptTestHost.waitUntil {
                controller.state == .recording
                    && findButton(labeled: "Transcribe recording", in: hosted.host.view) != nil
            }
            let finishButton = try #require(findButton(labeled: "Transcribe recording", in: hosted.host.view))
            let customAction = try #require(finishButton.accessibilityCustomActions?.first)
            #expect(customAction.actionHandler?(customAction) == true)
            try await DictationTestHarness.waitUntil { voice.client.callCount == 1 }
            #expect(controller.hasPendingAutoSend && hosted.tapButton(accessibilityLabel: "Restore unsent message"))
            try await TranscriptTestHost.waitUntil { harness.store.chat(session.key).restorableDrafts.isEmpty }
            #expect(!controller.hasPendingAutoSend)

            var unexpectedSendCount = 0
            let watcher = Task {
                if let unexpected = try? await harness.nextRequest(method: "chat.send") {
                    unexpectedSendCount += 1
                    harness.replyJSON(id: unexpected.id, payload: #"{"runId":"r-unexpected"}"#)
                }
            }
            defer { watcher.cancel() }

            voice.client.resolveCall(index: 0, result: .success("spoken tail"))
            try await TranscriptTestHost.waitUntil {
                controller.state == .idle && hosted.findComposerTextView()?.text.contains("spoken tail") == true
                    && hosted.isButtonEnabled(accessibilityLabel: "Send")
            }
            try await Task.sleep(for: .milliseconds(30))
            watcher.cancel()
            let mergedText = try #require(hosted.findComposerTextView()?.text)
            #expect(unexpectedSendCount == 0 && harness.store.chat(session.key).localTurns.isEmpty)
            #expect(!harness.store.chat(session.key).sending && mergedText.contains("First unsent"))
            #expect(mergedText.contains("Second draft") && mergedText.contains("spoken tail"))

            // Explicit Send proves the restored photo remained attached in the editable composer.
            #expect(hosted.tapButton(accessibilityLabel: "Send"))
            let explicitReq = try await harness.nextRequest(method: "chat.send")
            let sentTurn = try #require(harness.store.chat(session.key).localTurns.last)
            #expect(sentTurn.draftImages.count == 1 && sentTurn.text == mergedText)
            harness.replyJSON(id: explicitReq.id, payload: #"{"runId":"r-explicit"}"#)
        }
    }

    private func seedSecondDraftAndUnsentRecovery(
        in hosted: VoiceHostedChat, sessionKey: String, harness: StoreHarness
    ) async throws {
        let textView = try #require(hosted.findComposerTextView())
        textView.text = "Second draft"
        textView.delegate?.textViewDidChange?(textView)
        var chat = harness.store.chat(sessionKey)
        chat.enqueueRestorableDraft(
            RestorableDraft(
                draftID: UUID(), text: "First unsent",
                images: [DraftImage(data: Self.samplePNGData(), origin: .file)],
                kind: .unsent, errorMessage: "Send failed"
            )
        )
        harness.store.chats[sessionKey] = chat
        try await TranscriptTestHost.waitUntil {
            hosted.isButtonEnabled(accessibilityLabel: "Restore unsent message")
        }
    }

    private func findButton(labeled label: String, in view: UIView) -> CircularMenuUIButton? {
        if let button = view as? CircularMenuUIButton, button.accessibilityLabel == label { return button }
        for subview in view.subviews {
            if let button = findButton(labeled: label, in: subview) { return button }
        }
        return nil
    }

    private func countSubviews<T: UIView>(ofType type: T.Type, in view: UIView, excluding: UIView? = nil) -> Int {
        if let excluding, view === excluding { return 0 }
        let selfCount = view is T ? 1 : 0
        return selfCount + view.subviews.reduce(0) { $0 + countSubviews(ofType: type, in: $1, excluding: excluding) }
    }

    private static func samplePNGData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData {
            UIColor.systemBlue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }
}
