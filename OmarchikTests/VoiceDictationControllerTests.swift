import Foundation
import Testing

@testable import Omarchik

@MainActor
struct VoiceDictationControllerTests {
    @Test(.timeLimit(.minutes(1))) func doubleTapDuringPermissionStartsOnlyOnce() async throws {
        let harness = try DictationTestHarness(permission: .undetermined)
        defer { harness.cleanup() }

        let first = Task { await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor()) }
        try await DictationTestHarness.waitUntil { harness.recorder.permissionRequests == 1 }
        #expect(harness.controller.state == .requestingPermission)

        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        #expect(harness.recorder.permissionRequests == 1)

        harness.recorder.resolvePermission(true)
        await first.value
        #expect(harness.controller.state == .recording)
        #expect(harness.recorder.startCalls == 1)
    }

    @Test(.timeLimit(.minutes(1))) func permissionResolvingAfterNavigationDoesNotStartRecording() async throws {
        let harness = try DictationTestHarness(permission: .undetermined)
        defer { harness.cleanup() }

        let startTask = Task { await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor()) }
        try await DictationTestHarness.waitUntil { harness.recorder.permissionRequests == 1 }

        harness.controller.handleViewDisappear()
        #expect(harness.controller.state == .idle)

        harness.recorder.resolvePermission(true)
        await startTask.value
        #expect(harness.controller.state == .idle)
        #expect(harness.recorder.startCalls == 0)
    }

    @Test(.timeLimit(.minutes(1))) func doneVsMaxDurationRaceTriggersOnlyOneTranscription() async throws {
        let harness = try DictationTestHarness(permission: .granted)
        defer { harness.cleanup() }

        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        let clip = try harness.makeClip(duration: 600)
        harness.recorder.emit(.maxDurationReached(clip))
        harness.controller.finishRecordingAndTranscribe()

        try await DictationTestHarness.waitUntil {
            if case .readyToInsert = harness.controller.state { return true }
            return false
        }
        #expect(harness.client.callCount == 1)
        harness.controller.confirmInsertionCommitted()
        #expect(harness.controller.state == .idle)
        #expect(!FileManager.default.fileExists(atPath: clip.url.path))
    }

    @Test(.timeLimit(.minutes(1))) func staleUploadCallbackAfterCancelAndRetryIsIgnored() async throws {
        let harness = try DictationTestHarness(permission: .granted, gatedUpload: true)
        defer { harness.cleanup() }

        let clip = try harness.makeClip(duration: 8)
        harness.recorder.nextClip = clip
        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.controller.finishRecordingAndTranscribe()
        try await DictationTestHarness.waitUntil { harness.client.callCount == 1 }

        harness.controller.requestDiscard()
        #expect(harness.controller.state == .failed(clip: clip, error: .cancelled))
        #expect(FileManager.default.fileExists(atPath: clip.url.path))

        harness.controller.retryTranscription()
        try await DictationTestHarness.waitUntil { harness.client.callCount == 2 }
        harness.client.resolveCall(index: 0, result: .success("Stale transcript"))
        try await Task.sleep(for: .milliseconds(20))
        #expect(harness.controller.state == .transcribing(clip: clip))

        harness.client.resolveCall(index: 1, result: .success("Fresh transcript"))
        try await DictationTestHarness.waitUntil {
            if case .readyToInsert(_, let text) = harness.controller.state { return text == "Fresh transcript" }
            return false
        }
        #expect(FileManager.default.fileExists(atPath: clip.url.path))
        harness.controller.confirmInsertionCommitted()
        #expect(harness.controller.state == .idle)
        #expect(!FileManager.default.fileExists(atPath: clip.url.path))
    }

    @Test(.timeLimit(.minutes(1))) func lateDiscardInReadyToInsertPreservesClipUntilCommit() async throws {
        let harness = try DictationTestHarness(permission: .granted, gatedUpload: true)
        defer { harness.cleanup() }

        let clip = try harness.makeClip(duration: 8)
        harness.recorder.nextClip = clip
        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.controller.finishRecordingAndTranscribe()
        try await DictationTestHarness.waitUntil { harness.client.callCount == 1 }

        harness.client.resolveCall(index: 0, result: .success("Completed transcript"))
        try await DictationTestHarness.waitUntil {
            harness.controller.state == .readyToInsert(clip: clip, transcript: "Completed transcript")
        }
        harness.controller.requestDiscard()
        #expect(harness.controller.state == .readyToInsert(clip: clip, transcript: "Completed transcript"))
        #expect(harness.controller.activeAlert == nil && FileManager.default.fileExists(atPath: clip.url.path))
        harness.controller.confirmInsertionCommitted()
        #expect(harness.controller.state == .idle && !FileManager.default.fileExists(atPath: clip.url.path))
    }

    @Test(.timeLimit(.minutes(1))) func discardGuardSeparatesShortInstantFromFiveSecondPauseConfirm() async throws {
        let harness = try DictationTestHarness(permission: .granted)
        defer { harness.cleanup() }

        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.recorder.stopError = VoiceRecorderError.recordingTooShort
        harness.controller.finishRecordingAndTranscribe()
        #expect(harness.controller.state == .idle)
        #expect(harness.controller.statusNotice == VoiceRecorderError.recordingTooShort.localizedDescription)
        harness.recorder.stopError = nil

        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.recorder.elapsed = 3.2
        harness.controller.requestDiscard()
        #expect(harness.controller.state == .idle)
        #expect(harness.controller.activeAlert == nil)
        #expect(harness.recorder.cancelCalls == 1)

        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.recorder.elapsed = 6.5
        harness.controller.requestDiscard()
        #expect(harness.controller.state == .pausedForDiscardConfirm)
        #expect(harness.controller.activeAlert == .discardConfirmation)
        #expect(harness.controller.elapsedSeconds == 6.5)

        harness.controller.continueAfterDiscardCancel()
        #expect(harness.controller.state == .recording)
        #expect(harness.controller.activeAlert == nil)

        harness.controller.requestDiscard()
        #expect(harness.controller.state == .pausedForDiscardConfirm)
        harness.controller.confirmDiscard()
        #expect(harness.controller.state == .idle)
        #expect(harness.recorder.cancelCalls == 2)
    }

    @Test(.timeLimit(.minutes(1))) func failedClipRetainsAudioAndRetriesWithUpdatedKeychainKey() async throws {
        let harness = try DictationTestHarness(permission: .granted, gatedUpload: true)
        defer { harness.cleanup() }

        let clip = try harness.makeClip(duration: 7)
        harness.recorder.nextClip = clip
        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.controller.finishRecordingAndTranscribe()
        try await DictationTestHarness.waitUntil { harness.client.callCount == 1 }
        #expect(harness.client.recordedKeys == ["REDACTED_INITIAL_KEY"])

        harness.client.resolveCall(index: 0, result: .failure(VoiceTranscriptionError.unauthorized))
        try await DictationTestHarness.waitUntil {
            harness.controller.state == .failed(clip: clip, error: .unauthorized)
        }
        #expect(FileManager.default.fileExists(atPath: clip.url.path))

        try harness.preferences.saveAPIKey("REDACTED_UPDATED_KEY")
        harness.controller.retryTranscription()
        try await DictationTestHarness.waitUntil { harness.client.callCount == 2 }
        #expect(harness.client.recordedKeys == ["REDACTED_INITIAL_KEY", "REDACTED_UPDATED_KEY"])

        harness.client.resolveCall(index: 1, result: .success("Recovered transcript"))
        try await DictationTestHarness.waitUntil {
            harness.controller.state == .readyToInsert(clip: clip, transcript: "Recovered transcript")
        }
        #expect(FileManager.default.fileExists(atPath: clip.url.path))
        harness.controller.confirmInsertionCommitted()
        #expect(!FileManager.default.fileExists(atPath: clip.url.path))
    }

    @Test func priorProcessOrphanSweepDeletesOldFilesBeforeNewClipsAreCreated() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "voice-orphan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stale = directory.appending(path: "stale-prior-process.m4a")
        try Data([0x01, 0x02]).write(to: stale)
        #expect(FileManager.default.fileExists(atPath: stale.path))
        VoiceAudioRecorder.cleanupOrphanedRecordings(in: directory)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        let fresh = directory.appending(path: "current-process.m4a")
        try Data([0x03, 0x04]).write(to: fresh)
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(VoiceAudioRecorder.normalizeMeterPower(-60) == 0 && VoiceAudioRecorder.normalizeMeterPower(-4) == 1)
        #expect(VoiceAudioRecorder.normalizeMeterPower(.nan) == 0 && !VoiceAudioRecorder.isReadableAudioFile(at: fresh))
    }

    @Test(.timeLimit(.minutes(1))) func permissionGrantWhileInactiveDefersUntilSceneActive() async throws {
        let harness = try DictationTestHarness(permission: .undetermined)
        defer { harness.cleanup() }
        let start = Task { await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor()) }
        try await DictationTestHarness.waitUntil { harness.recorder.permissionRequests == 1 }
        harness.manager.handleScenePhase(.inactive)
        harness.recorder.resolvePermission(true)
        await start.value
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.controller.state == .requestingPermission)
        harness.manager.handleScenePhase(.active)
        #expect(harness.recorder.startCalls == 1)
        #expect(harness.controller.state == .recording)
    }

    @Test(.timeLimit(.minutes(1))) func deferredInactivePermissionCancelsOnInvalidation() async throws {
        let background = try DictationTestHarness(permission: .undetermined)
        defer { background.cleanup() }
        let startBackground = Task {
            await background.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        }
        try await DictationTestHarness.waitUntil { background.recorder.permissionRequests == 1 }
        background.manager.handleScenePhase(.inactive)
        background.recorder.resolvePermission(true)
        await startBackground.value
        background.manager.handleScenePhase(.background)
        background.manager.handleScenePhase(.active)
        #expect(background.recorder.startCalls == 0 && background.controller.state == .idle)

        let gone = try DictationTestHarness(permission: .undetermined)
        defer { gone.cleanup() }
        let startGone = Task { await gone.controller.startDictation(anchor: DictationTestHarness.makeAnchor()) }
        try await DictationTestHarness.waitUntil { gone.recorder.permissionRequests == 1 }
        gone.manager.handleScenePhase(.inactive)
        gone.recorder.resolvePermission(true)
        await startGone.value
        gone.controller.handleViewDisappear()
        gone.manager.handleScenePhase(.active)
        #expect(gone.recorder.startCalls == 0 && gone.controller.state == .idle)

        let incog = try DictationTestHarness(permission: .undetermined)
        defer { incog.cleanup() }
        let startIncog = Task { await incog.controller.startDictation(anchor: DictationTestHarness.makeAnchor()) }
        try await DictationTestHarness.waitUntil { incog.recorder.permissionRequests == 1 }
        incog.manager.handleScenePhase(.inactive)
        incog.recorder.resolvePermission(true)
        await startIncog.value
        incog.setIncognito(true)
        incog.manager.handleScenePhase(.active)
        #expect(incog.recorder.startCalls == 0 && incog.controller.state == .idle)
        #expect(incog.controller.statusNotice == VoiceDictationController.incognitoDisabledNotice)
    }

    @Test(.timeLimit(.minutes(1))) func staleEncodeErrorIsIgnoredAndCurrentCancels() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "voice-encode-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var captures: [FakeAudioCapture] = []
        var events: [VoiceRecorderEvent] = []
        let recorder = VoiceAudioRecorder(
            recordingsDirectory: dir, validateAudioFile: { _ in true }, activateSession: {}, deactivateSession: {},
            makeCapture: { url, _, delegate in
                let capture = FakeAudioCapture(url: url, delegate: delegate)
                captures.append(capture)
                return capture
            }
        )
        recorder.onEvent = { if case .meterLevel = $0 {} else { events.append($0) } }

        try recorder.startRecording()
        let first = try #require(captures.last)
        #expect(FileManager.default.fileExists(atPath: first.url.path))
        first.delegate.triggerEncodeError()
        recorder.cancelAndDelete()
        #expect(first.clearedDelegateBeforeStop)
        try recorder.startRecording()
        let second = try #require(captures.last)
        try await Task.sleep(for: .milliseconds(30))
        #expect(recorder.isRecording && FileManager.default.fileExists(atPath: second.url.path) && events.isEmpty)

        second.delegate.triggerEncodeError()
        try await DictationTestHarness.waitUntil { !recorder.isRecording }
        #expect(events == [.encodeError] && !FileManager.default.fileExists(atPath: second.url.path))

        try recorder.startRecording()
        let third = try #require(captures.last)
        _ = recorder.pauseRecording()
        third.delegate.triggerEncodeError()
        try await DictationTestHarness.waitUntil { !recorder.isRecording }
        #expect(events == [.encodeError, .encodeError] && !FileManager.default.fileExists(atPath: third.url.path))

        third.delegate.triggerEncodeError()
        try await Task.sleep(for: .milliseconds(20))
        #expect(events.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func idleTimerLeaseTracksLifecycleAndScopeReset() async throws {
        let makeAnchor = DictationTestHarness.makeAnchor
        let harness = try DictationTestHarness(permission: .granted, initialIdleTimerDisabled: false)
        defer { harness.cleanup() }
        #expect(!harness.idleTimerDisabled)
        await harness.controller.startDictation(anchor: makeAnchor())
        #expect(harness.idleTimerDisabled)
        harness.recorder.elapsed = 6
        harness.controller.requestDiscard()
        #expect(harness.controller.state == .pausedForDiscardConfirm && !harness.idleTimerDisabled)
        harness.controller.continueAfterDiscardCancel()
        #expect(harness.controller.state == .recording && harness.idleTimerDisabled)

        harness.recorder.nextClip = try harness.makeClip(duration: 6)
        harness.controller.finishRecordingAndTranscribe()
        #expect(!harness.idleTimerDisabled)
        try await DictationTestHarness.waitUntil {
            if case .readyToInsert = harness.controller.state { return true }
            return false
        }
        harness.controller.confirmInsertionCommitted()

        harness.recorder.resumeShouldSucceed = false
        await harness.controller.startDictation(anchor: makeAnchor())
        harness.recorder.elapsed = 6
        harness.controller.requestDiscard()
        harness.controller.continueAfterDiscardCancel()
        #expect(!harness.idleTimerDisabled)
        harness.controller.confirmDiscard()
        harness.recorder.resumeShouldSucceed = true

        for event: VoiceRecorderEvent in [.interruptedInvalid, .mediaServicesResetInvalid, .encodeError] {
            await harness.controller.startDictation(anchor: makeAnchor())
            #expect(harness.idleTimerDisabled)
            harness.recorder.emit(event)
            #expect(!harness.idleTimerDisabled)
        }
        await harness.controller.startDictation(anchor: makeAnchor())
        harness.controller.handleSceneBackground()
        #expect(!harness.idleTimerDisabled)
        harness.controller.confirmDiscard()
        await harness.controller.startDictation(anchor: makeAnchor())
        harness.manager.resetConnectionScope(to: UUID())
        #expect(!harness.idleTimerDisabled)
    }

    @Test(.timeLimit(.minutes(1))) func idleTimerLeasePreservesTrueBaselineAndMultiLease() async throws {
        let makeAnchor = DictationTestHarness.makeAnchor
        let trueHarness = try DictationTestHarness(permission: .granted, initialIdleTimerDisabled: true)
        defer { trueHarness.cleanup() }
        trueHarness.recorder.startError = VoiceRecorderError.captureFailed
        await trueHarness.controller.startDictation(anchor: makeAnchor())
        #expect(trueHarness.idleTimerDisabled)
        trueHarness.recorder.startError = nil
        await trueHarness.controller.startDictation(anchor: makeAnchor())
        trueHarness.recorder.elapsed = 6
        trueHarness.controller.requestDiscard()
        #expect(trueHarness.idleTimerDisabled)
        trueHarness.controller.confirmDiscard()
        #expect(trueHarness.idleTimerDisabled)
        await trueHarness.controller.startDictation(anchor: makeAnchor())
        trueHarness.manager.resetConnectionScope(to: UUID())
        #expect(trueHarness.idleTimerDisabled)

        let version = UUID()
        var recorders: [FakeVoiceRecorder] = []
        let multi = try DictationTestHarness(
            permission: .granted, connectionVersion: version, initialIdleTimerDisabled: false,
            makeRecorder: {
                let rec = FakeVoiceRecorder(permission: .granted)
                recorders.append(rec)
                return rec
            }
        )
        defer { multi.cleanup() }
        let second = multi.manager.controller(for: "session-2", connectionVersion: version) { false }
        await multi.controller.startDictation(anchor: makeAnchor())
        await second.startDictation(anchor: makeAnchor())
        #expect(multi.idleTimerDisabled)
        recorders[0].elapsed = 2
        multi.controller.requestDiscard()
        #expect(multi.idleTimerDisabled)
        recorders[1].elapsed = 2
        second.requestDiscard()
        #expect(!multi.idleTimerDisabled)
    }
}

@MainActor
private final class FakeAudioCapture: VoiceAudioCapture {
    let url: URL
    let delegate: AudioRecorderDelegateProxy
    private(set) var clearedDelegateBeforeStop = false
    private var didClearDelegate = false
    init(url: URL, delegate: AudioRecorderDelegateProxy) {
        self.url = url
        self.delegate = delegate
    }
    func prepareToRecord() -> Bool {
        (try? Data(repeating: 0x22, count: 32).write(to: url, options: .atomic)) != nil
    }
    func record() -> Bool { true }
    func pause() {}
    func stop() { clearedDelegateBeforeStop = didClearDelegate }
    func updateMeters() {}
    func averagePower(forChannel channelNumber: Int) -> Float { -10 }
    func clearDelegate() { didClearDelegate = true }
}
