import Foundation
import Synchronization
import Testing

@testable import Omarchik

@MainActor
struct VoiceDictationEdgeCasesTests {
    @Test(.timeLimit(.minutes(1))) func backgroundDuringDiscardFinalizesAndStaleContinueKeepsClip() async throws {
        let harness = try DictationTestHarness(permission: .granted)
        defer { harness.cleanup() }

        let clip = try harness.makeClip(duration: 9)
        harness.recorder.nextClip = clip
        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.recorder.elapsed = 9
        harness.controller.requestDiscard()
        #expect(harness.controller.state == .pausedForDiscardConfirm)
        #expect(harness.controller.activeAlert == .discardConfirmation)

        harness.controller.handleSceneBackground()
        #expect(harness.controller.state == .pausedCaptured(clip: clip))
        #expect(harness.controller.activeAlert == nil)

        harness.controller.continueAfterDiscardCancel()
        #expect(harness.controller.state == .pausedCaptured(clip: clip))
        #expect(harness.recorder.resumeCalls == 0)

        harness.controller.finishRecordingAndTranscribe()
        try await DictationTestHarness.waitUntil {
            if case .readyToInsert = harness.controller.state { return true }
            return false
        }
        #expect(harness.client.callCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func failedResumeOnContinueRecoversValidClipOrClearsUnusableFile() async throws {
        let validHarness = try DictationTestHarness(permission: .granted)
        defer { validHarness.cleanup() }
        let clip = try validHarness.makeClip(duration: 7)
        validHarness.recorder.nextClip = clip
        validHarness.recorder.resumeShouldSucceed = false
        await validHarness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        validHarness.recorder.elapsed = 7
        validHarness.controller.requestDiscard()
        validHarness.controller.continueAfterDiscardCancel()
        #expect(validHarness.controller.state == .pausedCaptured(clip: clip))

        let invalidHarness = try DictationTestHarness(permission: .granted)
        defer { invalidHarness.cleanup() }
        invalidHarness.recorder.resumeShouldSucceed = false
        invalidHarness.recorder.stopError = VoiceRecorderError.audioUnavailable
        await invalidHarness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        invalidHarness.recorder.elapsed = 7
        invalidHarness.controller.requestDiscard()
        invalidHarness.controller.continueAfterDiscardCancel()
        #expect(invalidHarness.controller.state == .idle)
        #expect(invalidHarness.controller.statusNotice == VoiceRecorderError.audioUnavailable.localizedDescription)
    }

    @Test(.timeLimit(.minutes(1))) func mediaResetAndInterruptionHandleValidAndUnusableClips() async throws {
        let harness = try DictationTestHarness(permission: .granted, gatedUpload: true)
        defer { harness.cleanup() }

        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.recorder.emit(.mediaServicesResetInvalid)
        #expect(harness.controller.state == .idle)
        #expect(harness.controller.statusNotice == VoiceRecorderError.audioUnavailable.localizedDescription)

        let clip = try harness.makeClip(duration: 4.5)
        await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        harness.recorder.emit(.interruptedFinalized(clip))
        #expect(harness.controller.state == .pausedCaptured(clip: clip))
        #expect(harness.controller.elapsedSeconds == 4.5)

        // Cancelling a < 5 s upload discards immediately and deletes file.
        harness.controller.finishRecordingAndTranscribe()
        try await DictationTestHarness.waitUntil { harness.client.callCount == 1 }
        harness.controller.requestDiscard()
        #expect(harness.controller.state == .idle)
        #expect(!FileManager.default.fileExists(atPath: clip.url.path))
        try await DictationTestHarness.waitUntil { harness.client.wasCancelled(index: 0) }
        harness.client.resolveCall(index: 0, result: .failure(CancellationError()))
        try await DictationTestHarness.waitUntil { harness.client.completedCallCount == 1 }
        #expect(harness.client.pendingContinuationCount == 0)
        #expect(harness.controller.state == .idle)
    }

    @Test(.timeLimit(.minutes(1))) func lateIncognitoBlocksPermissionCompletionAndPurgesRetryableClip() async throws {
        let harness = try DictationTestHarness(permission: .undetermined)
        defer { harness.cleanup() }

        let startTask = Task { await harness.controller.startDictation(anchor: DictationTestHarness.makeAnchor()) }
        try await DictationTestHarness.waitUntil { harness.recorder.permissionRequests == 1 }
        harness.setIncognito(true)
        harness.recorder.resolvePermission(true)
        await startTask.value
        #expect(harness.controller.state == .idle)
        #expect(harness.recorder.startCalls == 0)
        #expect(harness.controller.statusNotice == VoiceDictationController.incognitoDisabledNotice)

        let scopeVersion = UUID()
        let second = try DictationTestHarness(permission: .granted, gatedUpload: true, connectionVersion: scopeVersion)
        defer { second.cleanup() }
        let clip = try second.makeClip(duration: 8)
        second.recorder.nextClip = clip
        let controller = second.manager.controller(for: "s1", connectionVersion: scopeVersion) { false }
        await controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        controller.finishRecordingAndTranscribe()
        try await DictationTestHarness.waitUntil { second.client.callCount == 1 }
        second.client.resolveCall(index: 0, result: .failure(VoiceTranscriptionError.network))
        try await DictationTestHarness.waitUntil { controller.state == .failed(clip: clip, error: .network) }

        second.manager.recordIncognitoSessions(["s1"])
        #expect(controller.state == .idle)
        #expect(!FileManager.default.fileExists(atPath: clip.url.path))
        #expect(controller.statusNotice == VoiceDictationController.incognitoDisabledNotice)

        let retryHarness = try DictationTestHarness(permission: .granted, gatedUpload: true)
        defer { retryHarness.cleanup() }
        let retryClip = try retryHarness.makeClip(duration: 6)
        retryHarness.recorder.nextClip = retryClip
        await retryHarness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        retryHarness.controller.finishRecordingAndTranscribe()
        try await DictationTestHarness.waitUntil { retryHarness.client.callCount == 1 }
        retryHarness.client.resolveCall(index: 0, result: .failure(VoiceTranscriptionError.network))
        try await DictationTestHarness.waitUntil {
            retryHarness.controller.state == .failed(clip: retryClip, error: .network)
        }
        retryHarness.setIncognito(true)
        retryHarness.controller.retryTranscription()
        #expect(retryHarness.controller.state == .idle)
        #expect(retryHarness.client.callCount == 1)
        #expect(!FileManager.default.fileExists(atPath: retryClip.url.path))
    }

    @Test(.timeLimit(.minutes(1))) func gatewayConnectionVersionResetPurgesClipsForSameSessionKey() async throws {
        let versionA = UUID()
        let versionB = UUID()
        let harness = try DictationTestHarness(permission: .granted, gatedUpload: true, connectionVersion: versionA)
        defer { harness.cleanup() }

        let clip = try harness.makeClip(duration: 10)
        harness.recorder.nextClip = clip
        let controllerA = harness.manager.controller(for: "shared-session", connectionVersion: versionA) { false }
        await controllerA.startDictation(anchor: DictationTestHarness.makeAnchor())
        controllerA.finishRecordingAndTranscribe()
        try await DictationTestHarness.waitUntil { harness.client.callCount == 1 }

        harness.manager.resetConnectionScope(to: versionB)
        #expect(controllerA.state == .idle)
        #expect(!FileManager.default.fileExists(atPath: clip.url.path))
        try await DictationTestHarness.waitUntil { harness.client.wasCancelled(index: 0) }
        harness.client.resolveCall(index: 0, result: .failure(CancellationError()))
        try await DictationTestHarness.waitUntil { harness.client.completedCallCount == 1 }
        #expect(harness.client.pendingContinuationCount == 0)
        #expect(controllerA.state == .idle)

        let controllerB = harness.manager.controller(for: "shared-session", connectionVersion: versionB) { false }
        #expect(controllerB !== controllerA)
        #expect(controllerB.state == .idle)

        let priorStarts = harness.recorder.startCalls
        await controllerA.startDictation(anchor: DictationTestHarness.makeAnchor())
        #expect(controllerA.state == .idle)
        #expect(harness.recorder.startCalls == priorStarts)

        let staleLookup = harness.manager.controller(for: "shared-session", connectionVersion: versionA) { false }
        await staleLookup.startDictation(anchor: DictationTestHarness.makeAnchor())
        #expect(staleLookup.state == .idle)
        #expect(harness.recorder.startCalls == priorStarts)
    }

    @Test(.timeLimit(.minutes(1))) func lateIncognitoOnDoneAndMaxDurationDeletesClipWithoutUpload() async throws {
        let doneHarness = try DictationTestHarness(permission: .granted)
        defer { doneHarness.cleanup() }
        let doneClip = try doneHarness.makeClip(duration: 6)
        doneHarness.recorder.nextClip = doneClip
        await doneHarness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        doneHarness.setIncognito(true)
        doneHarness.controller.finishRecordingAndTranscribe()
        #expect(doneHarness.controller.state == .idle)
        #expect(doneHarness.client.callCount == 0)
        #expect(!FileManager.default.fileExists(atPath: doneClip.url.path))
        #expect(doneHarness.controller.statusNotice == VoiceDictationController.incognitoDisabledNotice)

        let maxHarness = try DictationTestHarness(permission: .granted)
        defer { maxHarness.cleanup() }
        let maxClip = try maxHarness.makeClip(duration: 600)
        await maxHarness.controller.startDictation(anchor: DictationTestHarness.makeAnchor())
        maxHarness.setIncognito(true)
        maxHarness.recorder.emit(.maxDurationReached(maxClip))
        #expect(maxHarness.controller.state == .idle)
        #expect(maxHarness.client.callCount == 0)
        #expect(!FileManager.default.fileExists(atPath: maxClip.url.path))
        #expect(maxHarness.controller.statusNotice == VoiceDictationController.incognitoDisabledNotice)
    }
}

@MainActor
final class DictationTestHarness {
    let manager: VoiceDictationManager
    let controller: VoiceDictationController
    let recorder: FakeVoiceRecorder
    let client: FakeVoiceTranscriptionClient
    let preferences: VoicePreferencesStore
    let directory: URL
    let suiteName: String
    let defaults: UserDefaults
    var idleTimerDisabled: Bool
    private var incognito = false

    init(
        permission: VoicePermissionStatus, gatedUpload: Bool = false, connectionVersion: UUID = UUID(),
        initialIdleTimerDisabled: Bool = false, makeRecorder: (() -> any VoiceRecorderProtocol)? = nil
    ) throws {
        let id = UUID().uuidString
        suiteName = "omarchik.voice.controller.test.\(id)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        directory = FileManager.default.temporaryDirectory.appending(path: "voice-ctrl-\(id)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        idleTimerDisabled = initialIdleTimerDisabled
        preferences = VoicePreferencesStore(credentials: TestCredentials(), defaults: defaults)
        try preferences.saveAPIKey("REDACTED_INITIAL_KEY")
        let defaultRecorder = FakeVoiceRecorder(permission: permission)
        self.recorder = defaultRecorder
        let client = FakeVoiceTranscriptionClient(gated: gatedUpload)
        self.client = client
        var readIdle: () -> Bool = { initialIdleTimerDisabled }
        var writeIdle: (Bool) -> Void = { _ in }
        let lease = VoiceIdleTimerLease(getDisabled: { readIdle() }, setDisabled: { writeIdle($0) })
        manager = VoiceDictationManager(
            preferences: preferences, transcriptionClient: client, diagnostics: SilentDiagnostics(),
            initialConnectionVersion: connectionVersion, makeRecorder: makeRecorder ?? { defaultRecorder },
            idleTimerLease: lease
        )
        var checkIncognito: () -> Bool = { false }
        controller = manager.controller(for: "session-1", connectionVersion: connectionVersion) { checkIncognito() }
        checkIncognito = { [weak self] in self?.incognito ?? false }
        readIdle = { [weak self] in self?.idleTimerDisabled ?? initialIdleTimerDisabled }
        writeIdle = { [weak self] in self?.idleTimerDisabled = $0 }
    }

    func setIncognito(_ value: Bool) { incognito = value }

    func makeClip(duration: TimeInterval) throws -> VoiceRecordingClip {
        let url = directory.appending(path: "clip-\(UUID().uuidString).m4a")
        let data = Data(repeating: 0x11, count: 64)
        try data.write(to: url, options: .atomic)
        return VoiceRecordingClip(url: url, durationSeconds: duration, byteCount: data.count)
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    static func makeAnchor() -> VoiceInsertionAnchor {
        VoiceInsertionAnchor(draftInstanceID: UUID(), textRevision: 0, selectionUTF16: NSRange(location: 0, length: 0))
    }

    static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { throw VoiceTranscriptionError.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
final class FakeVoiceRecorder: VoiceRecorderProtocol {
    var onEvent: ((VoiceRecorderEvent) -> Void)?
    private(set) var isRecording = false
    private(set) var isPaused = false
    var elapsed: TimeInterval = 2
    var permission: VoicePermissionStatus
    var nextClip: VoiceRecordingClip?
    var startError: (any Error)?
    var stopError: (any Error)?
    var resumeShouldSucceed = true
    private(set) var permissionRequests = 0
    private(set) var startCalls = 0
    private(set) var resumeCalls = 0
    private(set) var cancelCalls = 0
    private var permissionContinuation: CheckedContinuation<Bool, Never>?

    init(permission: VoicePermissionStatus) { self.permission = permission }
    var currentElapsedSeconds: TimeInterval { elapsed }
    func recordPermission() -> VoicePermissionStatus { permission }
    func deleteClipFile(at url: URL) { try? FileManager.default.removeItem(at: url) }
    func emit(_ event: VoiceRecorderEvent) { onEvent?(event) }

    func requestRecordPermission() async -> Bool {
        permissionRequests += 1
        return await withCheckedContinuation { permissionContinuation = $0 }
    }

    func resolvePermission(_ granted: Bool) {
        permission = granted ? .granted : .denied
        permissionContinuation?.resume(returning: granted)
        permissionContinuation = nil
    }

    func startRecording() throws {
        startCalls += 1
        if let startError { throw startError }
        isRecording = true
        isPaused = false
    }

    func pauseRecording() -> TimeInterval {
        isPaused = true
        return elapsed
    }

    func resumeRecording() -> Bool {
        resumeCalls += 1
        guard resumeShouldSucceed else { return false }
        isPaused = false
        return true
    }

    func stopAndFinalize() throws -> VoiceRecordingClip {
        isRecording = false
        isPaused = false
        if let stopError { throw stopError }
        guard let nextClip else { throw VoiceRecorderError.audioUnavailable }
        return nextClip
    }

    func cancelAndDelete() {
        cancelCalls += 1
        isRecording = false
        isPaused = false
    }
}

final class FakeVoiceTranscriptionClient: VoiceTranscriptionClient, Sendable {
    private struct State {
        var keys: [String] = []
        var continuations: [CheckedContinuation<String, any Error>?] = []
        var pendingResults: [Int: Result<String, any Error>] = [:]
        var cancelledIndices: Set<Int> = []
        var completedCount = 0
    }

    private let gated: Bool
    private let state = Mutex(State())

    init(gated: Bool) { self.gated = gated }

    var callCount: Int { state.withLock { $0.keys.count } }
    var recordedKeys: [String] { state.withLock { $0.keys } }
    var completedCallCount: Int { state.withLock { $0.completedCount } }
    var pendingContinuationCount: Int { state.withLock { $0.continuations.compactMap(\.self).count } }
    func wasCancelled(index: Int) -> Bool { state.withLock { $0.cancelledIndices.contains(index) } }

    func resolveCall(index: Int, result: Result<String, any Error>) {
        let continuation: CheckedContinuation<String, any Error>? = state.withLock { current in
            if index < current.continuations.count, let waiting = current.continuations[index] {
                current.continuations[index] = nil
                return waiting
            }
            current.pendingResults[index] = result
            return nil
        }
        continuation?.resume(with: result)
    }

    func transcribe(
        audioFileURL: URL, durationMilliseconds: Int64, apiKey: String, options: VoiceTranscriptionOptions
    ) async throws -> String {
        let index: Int = state.withLock { current in
            let nextIndex = current.keys.count
            current.keys.append(apiKey)
            current.continuations.append(nil)
            return nextIndex
        }
        guard gated else {
            state.withLock { $0.completedCount += 1 }
            return "Transcribed text"
        }
        return try await withTaskCancellationHandler {
            defer { state.withLock { $0.completedCount += 1 } }
            return try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<String, any Error>? = state.withLock { current in
                    if let result = current.pendingResults.removeValue(forKey: index) { return result }
                    current.continuations[index] = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            state.withLock { _ = $0.cancelledIndices.insert(index) }
        }
    }
}
