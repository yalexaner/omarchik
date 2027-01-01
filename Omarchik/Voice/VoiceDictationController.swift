import Foundation
import Observation

@MainActor
@Observable
final class VoiceDictationController {
    static let discardConfirmationThresholdSeconds: TimeInterval = 5
    static let waveformCapacity = 40
    static let incognitoDisabledNotice = "Voice dictation is disabled in incognito chats."

    private(set) var state: VoiceDictationState = .idle {
        didSet {
            if (oldValue == .recording) != (state == .recording) { onRecordingActiveChange(state == .recording) }
        }
    }
    private(set) var waveformSamples: [Float] = []
    private(set) var elapsedSeconds: TimeInterval = 0
    private(set) var insertionAnchor: VoiceInsertionAnchor?
    private(set) var statusNotice: String?
    var activeAlert: VoiceDictationAlert?

    @ObservationIgnored private let recorder: any VoiceRecorderProtocol
    @ObservationIgnored private let transcriptionClient: any VoiceTranscriptionClient
    @ObservationIgnored private let preferences: VoicePreferencesStore
    @ObservationIgnored private let diagnostics: any DiagnosticsSink
    @ObservationIgnored private let isIncognito: () -> Bool
    @ObservationIgnored private let scenePhase: () -> VoiceScenePhase
    @ObservationIgnored private let isScopeActive: () -> Bool
    @ObservationIgnored private let onRecordingActiveChange: (Bool) -> Void
    @ObservationIgnored private var isViewVisible = true
    @ObservationIgnored private var activeAttemptID = UUID()
    @ObservationIgnored private var pendingCaptureAttemptID: UUID?
    @ObservationIgnored private var uploadTask: Task<Void, Never>?

    init(
        recorder: any VoiceRecorderProtocol,
        transcriptionClient: any VoiceTranscriptionClient,
        preferences: VoicePreferencesStore,
        diagnostics: any DiagnosticsSink = SilentDiagnostics(),
        isIncognito: @escaping () -> Bool = { false },
        scenePhase: @escaping () -> VoiceScenePhase = { .active },
        isScopeActive: @escaping () -> Bool = { true },
        onRecordingActiveChange: @escaping (Bool) -> Void = { _ in }
    ) {
        self.recorder = recorder
        self.transcriptionClient = transcriptionClient
        self.preferences = preferences
        self.diagnostics = diagnostics
        self.isIncognito = isIncognito
        self.scenePhase = scenePhase
        self.isScopeActive = isScopeActive
        self.onRecordingActiveChange = onRecordingActiveChange
        self.recorder.onEvent = { [weak self] event in self?.handleRecorderEvent(event) }
    }

    func handleViewAppear() { isViewVisible = true }
    func handleSceneBackground() { pauseOrCancelActiveCapture() }

    func handleSceneActive() {
        guard let attemptID = pendingCaptureAttemptID else { return }
        pendingCaptureAttemptID = nil
        guard activeAttemptID == attemptID, state == .requestingPermission else { return }
        guard isCaptureEligible else { return resetToIdle(notice: nil) }
        guard !rejectIfIncognito() else { return }
        beginCapture(attemptID: attemptID)
    }

    func handleViewDisappear() {
        isViewVisible = false
        pauseOrCancelActiveCapture()
    }

    func startDictation(anchor: VoiceInsertionAnchor) async {
        guard state == .idle, isScopeActive(), isViewVisible, scenePhase() != .background else { return }
        guard !rejectIfIncognito(), resolveAPIKey(for: nil) != nil else { return }
        switch recorder.recordPermission() {
        case .denied:
            log(.permissionDenied, error: .permissionDenied)
            activeAlert = .microphonePermissionDenied
        case .granted: beginCapture(attemptID: beginAttempt(anchor: anchor))
        case .undetermined:
            let attempt = beginAttempt(anchor: anchor)
            state = .requestingPermission
            handlePermissionResult(granted: await recorder.requestRecordPermission(), attemptID: attempt)
        }
    }

    func finishRecordingAndTranscribe() {
        switch state {
        case .recording:
            guard let clip = stopAndValidateCapture(phase: .recordStop) else { return }
            startTranscription(for: clip)
        case .pausedCaptured(let clip):
            activeAlert = nil
            startTranscription(for: clip)
        default: break
        }
    }

    func requestDiscard() {
        switch state {
        case .requestingPermission:
            invalidateActiveAttempt()
            resetToIdle(notice: nil)
        case .recording:
            let duration = recorder.currentElapsedSeconds
            if duration < Self.discardConfirmationThresholdSeconds {
                invalidateActiveAttempt()
                recorder.cancelAndDelete()
                log(.discard, durationMilliseconds: Self.milliseconds(duration))
                resetToIdle(notice: nil)
            } else {
                elapsedSeconds = recorder.pauseRecording()
                state = .pausedForDiscardConfirm
                activeAlert = .discardConfirmation
                log(.recordPause, durationMilliseconds: Self.milliseconds(elapsedSeconds))
            }
        case .pausedForDiscardConfirm: activeAlert = .discardConfirmation
        case .pausedCaptured(let clip), .failed(let clip, _):
            if clip.durationSeconds < Self.discardConfirmationThresholdSeconds {
                deleteAndReset(clip: clip)
            } else {
                activeAlert = .discardConfirmation
            }
        case .transcribing(let clip): cancelActiveUpload(for: clip)
        case .readyToInsert, .idle: break
        }
    }

    func confirmDiscard() {
        activeAlert = nil
        invalidateActiveAttempt()
        switch state {
        case .recording, .pausedForDiscardConfirm:
            recorder.cancelAndDelete()
            log(.discard, durationMilliseconds: Self.milliseconds(elapsedSeconds))
        case .pausedCaptured(let clip), .transcribing(let clip), .readyToInsert(let clip, _), .failed(let clip, _):
            recorder.deleteClipFile(at: clip.url)
            log(.discard, clip: clip)
        case .requestingPermission, .idle: break
        }
        resetToIdle(notice: nil)
    }

    func continueAfterDiscardCancel() {
        activeAlert = nil
        guard state == .pausedForDiscardConfirm else { return }
        if recorder.resumeRecording() {
            state = .recording
            log(.recordResume, durationMilliseconds: Self.milliseconds(elapsedSeconds))
        } else if let clip = stopAndValidateCapture(phase: .recordInterrupt) {
            state = .pausedCaptured(clip: clip)
        }
    }

    func retryTranscription() {
        guard case .failed(let clip, _) = state else { return }
        activeAlert = nil
        startTranscription(for: clip)
    }

    func confirmInsertionCommitted() {
        guard case .readyToInsert(let clip, _) = state else { return }
        recorder.deleteClipFile(at: clip.url)
        invalidateActiveAttempt()
        resetToIdle(notice: nil)
    }

    func purgeForIncognito() { purgeActiveState(notice: Self.incognitoDisabledNotice, recordIncognito: true) }
    func invalidateAndPurge() { purgeActiveState(notice: nil, recordIncognito: false) }

    private var isCapturing: Bool { state == .recording || state == .pausedForDiscardConfirm }
    private var isCaptureEligible: Bool { isViewVisible && scenePhase() == .active && isScopeActive() }

    private func rejectIfIncognito() -> Bool {
        guard isIncognito() else { return false }
        log(.recordCancel, error: .incognitoBlocked)
        resetToIdle(notice: Self.incognitoDisabledNotice)
        return true
    }

    private func pauseOrCancelActiveCapture() {
        if state == .requestingPermission {
            invalidateActiveAttempt()
            resetToIdle(notice: nil)
        } else if isCapturing {
            activeAlert = nil
            if let clip = stopAndValidateCapture(phase: .recordInterrupt) { state = .pausedCaptured(clip: clip) }
        }
    }

    private func handlePermissionResult(granted: Bool, attemptID: UUID) {
        guard activeAttemptID == attemptID, state == .requestingPermission else { return }
        let phase = scenePhase()
        guard isViewVisible, isScopeActive(), phase != .background else { return resetToIdle(notice: nil) }
        guard !rejectIfIncognito() else { return }
        guard granted else {
            log(.permissionDenied, error: .permissionDenied)
            resetToIdle(notice: nil)
            activeAlert = .microphonePermissionDenied
            return
        }
        if phase == .active { beginCapture(attemptID: attemptID) } else { pendingCaptureAttemptID = attemptID }
    }

    private func beginAttempt(anchor: VoiceInsertionAnchor) -> UUID {
        let attempt = UUID()
        activeAttemptID = attempt
        insertionAnchor = anchor
        statusNotice = nil
        activeAlert = nil
        return attempt
    }

    private func beginCapture(attemptID: UUID) {
        guard activeAttemptID == attemptID, isCaptureEligible, !isIncognito() else { return resetToIdle(notice: nil) }
        waveformSamples = []
        elapsedSeconds = 0
        do {
            try recorder.startRecording()
            state = .recording
            log(.recordStart)
        } catch {
            log(.recordCancel, error: .recorderFailed)
            resetToIdle(notice: error.localizedDescription)
        }
    }

    private func resolveAPIKey(for clip: VoiceRecordingClip?) -> String? {
        do {
            if let resolved = try preferences.apiKey(), !resolved.isEmpty { return resolved }
            recordAPIKeyFailure(for: clip, error: .missingKey, alert: .missingAPIKey)
        } catch {
            let notice = VoicePreferencesError.credentialsUnavailable.localizedDescription
            recordAPIKeyFailure(for: clip, error: .credentialsUnavailable, notice: notice)
        }
        return nil
    }

    private func recordAPIKeyFailure(
        for clip: VoiceRecordingClip?, error: DiagnosticEvent.VoiceErrorCategory,
        alert: VoiceDictationAlert? = nil, notice: String? = nil
    ) {
        if let clip { state = .failed(clip: clip, error: .missingAPIKey) } else { log(.recordCancel, error: error) }
        if let alert { activeAlert = alert }
        if let notice { statusNotice = notice }
    }

    private func stopAndValidateCapture(phase: DiagnosticEvent.VoicePhase) -> VoiceRecordingClip? {
        do {
            let clip = try recorder.stopAndFinalize()
            elapsedSeconds = clip.durationSeconds
            log(phase, clip: clip)
            return clip
        } catch VoiceRecorderError.recordingTooShort {
            log(.recordCancel, error: .tooShort)
            resetToIdle(notice: VoiceRecorderError.recordingTooShort.localizedDescription)
            return nil
        } catch {
            log(.recordCancel, error: .audioInvalid)
            resetToIdle(notice: VoiceRecorderError.audioUnavailable.localizedDescription)
            return nil
        }
    }

    private func deleteAndReset(clip: VoiceRecordingClip) {
        invalidateActiveAttempt()
        recorder.deleteClipFile(at: clip.url)
        log(.discard, clip: clip)
        resetToIdle(notice: nil)
    }

    private func cancelActiveUpload(for clip: VoiceRecordingClip) {
        invalidateActiveAttempt()
        log(.transcribeCancel, clip: clip, error: .cancelled)
        if clip.durationSeconds >= Self.discardConfirmationThresholdSeconds {
            state = .failed(clip: clip, error: .cancelled)
        } else {
            recorder.deleteClipFile(at: clip.url)
            resetToIdle(notice: nil)
        }
    }

    private func startTranscription(for clip: VoiceRecordingClip) {
        if state.retainedClip != clip { state = .pausedCaptured(clip: clip) }
        guard ensureUploadEligible(), let apiKey = resolveAPIKey(for: clip) else { return }
        let attempt = UUID()
        activeAttemptID = attempt
        uploadTask?.cancel()
        statusNotice = nil
        state = .transcribing(clip: clip)
        let options = preferences.transcriptionOptions
        let client = transcriptionClient
        uploadTask = Task { @MainActor [weak self] in
            do {
                let transcript = try await client.transcribe(
                    audioFileURL: clip.url, durationMilliseconds: clip.durationMilliseconds,
                    apiKey: apiKey, options: options
                )
                self?.finishUploadSuccess(transcript: transcript, clip: clip, attemptID: attempt)
            } catch {
                self?.finishUploadFailure(error: error, clip: clip, attemptID: attempt)
            }
        }
    }

    private func finishUploadSuccess(transcript: String, clip: VoiceRecordingClip, attemptID: UUID) {
        guard activeAttemptID == attemptID, case .transcribing(let current) = state, current == clip else { return }
        guard ensureUploadEligible() else { return }
        uploadTask = nil
        state = .readyToInsert(clip: clip, transcript: transcript)
    }

    private func ensureUploadEligible() -> Bool {
        if !isScopeActive() {
            invalidateAndPurge()
            return false
        }
        if isIncognito() {
            purgeForIncognito()
            return false
        }
        return true
    }

    private func finishUploadFailure(error: any Error, clip: VoiceRecordingClip, attemptID: UUID) {
        guard activeAttemptID == attemptID, case .transcribing(let current) = state, current == clip else { return }
        uploadTask = nil
        let mapped = (error as? VoiceTranscriptionError) ?? (error is CancellationError ? .cancelled : .network)
        state = .failed(clip: clip, error: mapped)
    }

    private func handleRecorderEvent(_ event: VoiceRecorderEvent) {
        switch event {
        case .meterLevel(let level, let elapsed):
            guard state == .recording else { return }
            elapsedSeconds = elapsed
            waveformSamples.append(level)
            if waveformSamples.count > Self.waveformCapacity { waveformSamples.removeFirst() }
        case .interruptedFinalized(let clip), .mediaServicesResetFinalized(let clip):
            guard isCapturing else { return }
            activeAlert = nil
            elapsedSeconds = clip.durationSeconds
            state = .pausedCaptured(clip: clip)
            log(.recordInterrupt, clip: clip)
        case .maxDurationReached(let clip):
            guard isCapturing else { return }
            activeAlert = nil
            elapsedSeconds = clip.durationSeconds
            log(.recordStop, clip: clip)
            startTranscription(for: clip)
        case .interruptedInvalid, .mediaServicesResetInvalid, .maxDurationInvalid, .encodeError:
            guard isCapturing else { return }
            activeAlert = nil
            log(.recordCancel, error: event == .encodeError ? .recorderFailed : .audioInvalid)
            resetToIdle(notice: VoiceRecorderError.audioUnavailable.localizedDescription)
        case .routeChanged: break
        }
    }

    private func purgeActiveState(notice: String?, recordIncognito: Bool) {
        let hadActivity = state != .idle
        invalidateActiveAttempt()
        activeAlert = nil
        if recorder.isRecording || recorder.isPaused { recorder.cancelAndDelete() }
        if let clip = state.retainedClip { recorder.deleteClipFile(at: clip.url) }
        if recordIncognito && hadActivity { log(.recordCancel, error: .incognitoBlocked) }
        resetToIdle(notice: hadActivity ? notice : nil)
    }

    private func invalidateActiveAttempt() {
        activeAttemptID = UUID()
        pendingCaptureAttemptID = nil
        uploadTask?.cancel()
        uploadTask = nil
    }

    private func resetToIdle(notice: String?) {
        pendingCaptureAttemptID = nil
        state = .idle
        waveformSamples = []
        elapsedSeconds = 0
        insertionAnchor = nil
        statusNotice = notice
    }

    private func log(
        _ phase: DiagnosticEvent.VoicePhase, clip: VoiceRecordingClip? = nil,
        durationMilliseconds: Int64? = nil, error: DiagnosticEvent.VoiceErrorCategory? = nil
    ) {
        let payload = DiagnosticEvent.VoiceDiagnostic(
            phase: phase, durationMilliseconds: clip?.durationMilliseconds ?? durationMilliseconds,
            audioBytes: clip?.byteCount, error: error
        )
        diagnostics.record(.voice(payload))
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int64 { Int64((seconds * 1_000).rounded()) }
}
