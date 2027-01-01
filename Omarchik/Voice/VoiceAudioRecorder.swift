import AVFAudio
import AVFoundation
import Foundation

@MainActor
final class VoiceAudioRecorder: VoiceRecorderProtocol {
    static let minimumDurationSeconds: TimeInterval = 0.4
    static let maxDurationSeconds: TimeInterval = 600
    static let meteringInterval: Duration = .milliseconds(66)

    nonisolated static var defaultRecordingsDirectory: URL {
        FileManager.default.temporaryDirectory.appending(path: "OmarchikVoice", directoryHint: .isDirectory)
    }

    nonisolated static func cleanupOrphanedRecordings(
        in directory: URL = VoiceAudioRecorder.defaultRecordingsDirectory
    ) {
        let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        for url in urls ?? [] { try? FileManager.default.removeItem(at: url) }
    }

    nonisolated static func normalizeMeterPower(_ decibels: Float) -> Float {
        let floor: Float = -55
        let ceiling: Float = -4
        guard decibels.isFinite else { return 0 }
        let clamped = min(max(decibels, floor), ceiling)
        return (clamped - floor) / (ceiling - floor)
    }

    nonisolated static func isReadableAudioFile(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
            let fileSize = values.fileSize, fileSize > 0,
            let audioFile = try? AVAudioFile(forReading: url)
        else { return false }
        return audioFile.length > 0 && audioFile.fileFormat.channelCount > 0
    }

    var onEvent: ((VoiceRecorderEvent) -> Void)?
    private(set) var isRecording = false
    private(set) var isPaused = false

    private let recordingsDirectory: URL
    private let validateAudioFile: (URL) -> Bool
    private let now: () -> ContinuousClock.Instant
    private let activateSession: @MainActor () throws -> Void
    private let deactivateSession: @MainActor () -> Void
    private let makeCapture: @MainActor (URL, [String: Any], AudioRecorderDelegateProxy) throws -> any VoiceAudioCapture
    private var recorder: (any VoiceAudioCapture)?
    private var delegateProxy: AudioRecorderDelegateProxy?
    private var currentFileURL: URL?
    private var accumulatedSeconds: TimeInterval = 0
    private var activeSegmentStart: ContinuousClock.Instant?
    private var sessionActive = false
    private var meteringTask: Task<Void, Never>?
    private var observerTokens: [any NSObjectProtocol] = []

    init(
        recordingsDirectory: URL = VoiceAudioRecorder.defaultRecordingsDirectory,
        validateAudioFile: @escaping (URL) -> Bool = VoiceAudioRecorder.isReadableAudioFile(at:),
        now: @escaping () -> ContinuousClock.Instant = { .now },
        activateSession: @escaping @MainActor () throws -> Void = VoiceAudioRecorder.defaultActivateSession,
        deactivateSession: @escaping @MainActor () -> Void = VoiceAudioRecorder.defaultDeactivateSession,
        makeCapture:
            @escaping @MainActor (URL, [String: Any], AudioRecorderDelegateProxy) throws -> any VoiceAudioCapture =
            VoiceAudioRecorder.defaultMakeCapture
    ) {
        self.recordingsDirectory = recordingsDirectory
        self.validateAudioFile = validateAudioFile
        self.now = now
        self.activateSession = activateSession
        self.deactivateSession = deactivateSession
        self.makeCapture = makeCapture
    }

    var currentElapsedSeconds: TimeInterval {
        guard let start = activeSegmentStart else { return accumulatedSeconds }
        return accumulatedSeconds + Self.seconds(from: start, to: now())
    }

    func recordPermission() -> VoicePermissionStatus {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        case .undetermined: .undetermined
        @unknown default: .denied
        }
    }

    func requestRecordPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func startRecording() throws {
        cancelAndDelete()
        try prepareProtectedDirectory()
        try activateAudioSession()

        let fileURL = recordingsDirectory.appending(path: "clip-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]

        do {
            let proxy = AudioRecorderDelegateProxy { [weak self] in
                Task { @MainActor [weak self] in self?.handleEncodeError(for: fileURL) }
            }
            let avRecorder = try makeCapture(fileURL, settings, proxy)
            guard avRecorder.prepareToRecord() else { throw VoiceRecorderError.captureFailed }
            try applyAndVerifyFileProtection(at: fileURL)
            guard avRecorder.record() else { throw VoiceRecorderError.captureFailed }
            recorder = avRecorder
            delegateProxy = proxy
            currentFileURL = fileURL
            accumulatedSeconds = 0
            activeSegmentStart = now()
            isRecording = true
            isPaused = false
            registerObservers()
            startMeteringLoop()
        } catch let error as VoiceRecorderError {
            cleanupFailedStart(fileURL: fileURL)
            throw error
        } catch {
            cleanupFailedStart(fileURL: fileURL)
            throw VoiceRecorderError.captureFailed
        }
    }

    func pauseRecording() -> TimeInterval {
        guard isRecording, !isPaused else { return currentElapsedSeconds }
        let frozen = freezeActiveDuration()
        stopMeteringLoop()
        recorder?.pause()
        isPaused = true
        return frozen
    }

    func resumeRecording() -> Bool {
        guard isRecording, isPaused, let recorder, recorder.record() else { return false }
        isPaused = false
        activeSegmentStart = now()
        startMeteringLoop()
        return true
    }

    func stopAndFinalize() throws -> VoiceRecordingClip {
        guard isRecording, let fileURL = currentFileURL else { throw VoiceRecorderError.audioUnavailable }
        let duration = freezeActiveDuration()
        teardownCaptureObjects(stopRecorder: true, deactivateSession: true)
        return try validateFinalizedClip(at: fileURL, duration: duration)
    }

    func cancelAndDelete() {
        let fileURL = currentFileURL
        _ = freezeActiveDuration()
        teardownCaptureObjects(stopRecorder: true, deactivateSession: true)
        if let fileURL { deleteClipFile(at: fileURL) }
    }

    func deleteClipFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func activateAudioSession() throws {
        do {
            try activateSession()
            sessionActive = true
        } catch {
            deactivateSessionIfNeeded()
            throw VoiceRecorderError.captureFailed
        }
    }

    private func cleanupFailedStart(fileURL: URL) {
        teardownCaptureObjects(stopRecorder: false, deactivateSession: true)
        deleteClipFile(at: fileURL)
    }

    private func prepareProtectedDirectory() throws {
        do {
            try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
            try applyAndVerifyFileProtection(at: recordingsDirectory)
        } catch let error as VoiceRecorderError {
            throw error
        } catch {
            throw VoiceRecorderError.fileProtectionFailed
        }
    }

    private func applyAndVerifyFileProtection(at url: URL) throws {
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path
            )
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let protection = attributes[.protectionKey] as? FileProtectionType
            #if targetEnvironment(simulator)
                if let protection, protection != .completeUntilFirstUserAuthentication {
                    throw VoiceRecorderError.fileProtectionFailed
                }
            #else
                guard protection == .completeUntilFirstUserAuthentication else {
                    throw VoiceRecorderError.fileProtectionFailed
                }
            #endif
        } catch let error as VoiceRecorderError {
            throw error
        } catch {
            throw VoiceRecorderError.fileProtectionFailed
        }
    }

    private func validateFinalizedClip(at fileURL: URL, duration: TimeInterval) throws -> VoiceRecordingClip {
        guard duration >= Self.minimumDurationSeconds else {
            deleteClipFile(at: fileURL)
            throw VoiceRecorderError.recordingTooShort
        }
        let byteCount = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard byteCount > 0, validateAudioFile(fileURL) else {
            deleteClipFile(at: fileURL)
            throw VoiceRecorderError.audioUnavailable
        }
        return VoiceRecordingClip(url: fileURL, durationSeconds: duration, byteCount: byteCount)
    }

    private func freezeActiveDuration() -> TimeInterval {
        if let start = activeSegmentStart {
            accumulatedSeconds += Self.seconds(from: start, to: now())
            activeSegmentStart = nil
        }
        return accumulatedSeconds
    }

    private func teardownCaptureObjects(stopRecorder: Bool, deactivateSession: Bool) {
        stopMeteringLoop()
        removeObservers()
        let activeRecorder = recorder
        recorder = nil
        delegateProxy = nil
        currentFileURL = nil
        isRecording = false
        isPaused = false
        accumulatedSeconds = 0
        activeSegmentStart = nil
        activeRecorder?.clearDelegate()
        if stopRecorder { activeRecorder?.stop() }
        if deactivateSession { deactivateSessionIfNeeded() } else { sessionActive = false }
    }

    private func deactivateSessionIfNeeded() {
        guard sessionActive else { return }
        sessionActive = false
        deactivateSession()
    }

    private func startMeteringLoop() {
        stopMeteringLoop()
        meteringTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.meteringInterval)
                guard !Task.isCancelled, let self else { return }
                self.pollMeteringTick()
            }
        }
    }

    private func stopMeteringLoop() {
        meteringTask?.cancel()
        meteringTask = nil
    }

    private func pollMeteringTick() {
        guard isRecording, !isPaused, let recorder else { return }
        let elapsed = currentElapsedSeconds
        if elapsed >= Self.maxDurationSeconds {
            handleExternalFinalization(stopRecorder: true, deactivateSession: true, kind: .maxDuration)
            return
        }
        recorder.updateMeters()
        onEvent?(.meterLevel(Self.normalizeMeterPower(recorder.averagePower(forChannel: 0)), elapsedSeconds: elapsed))
    }

    private func registerObservers() {
        removeObservers()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                guard typeRaw == AVAudioSession.InterruptionType.began.rawValue else { return }
                self?.handleExternalFinalization(stopRecorder: true, deactivateSession: true, kind: .interruption)
            }
        }
        let reset = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleExternalFinalization(stopRecorder: true, deactivateSession: false, kind: .mediaReset)
            }
        }
        let route = center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onEvent?(.routeChanged) }
        }
        observerTokens = [interruption, reset, route]
    }

    private func removeObservers() {
        for token in observerTokens { NotificationCenter.default.removeObserver(token) }
        observerTokens.removeAll()
    }

    private enum ExternalFinalizationKind { case interruption, mediaReset, maxDuration }

    private func handleExternalFinalization(
        stopRecorder: Bool, deactivateSession: Bool, kind: ExternalFinalizationKind
    ) {
        guard isRecording, let fileURL = currentFileURL else { return }
        let duration = freezeActiveDuration()
        teardownCaptureObjects(stopRecorder: stopRecorder, deactivateSession: deactivateSession)
        if let clip = try? validateFinalizedClip(at: fileURL, duration: duration) {
            switch kind {
            case .interruption: onEvent?(.interruptedFinalized(clip))
            case .mediaReset: onEvent?(.mediaServicesResetFinalized(clip))
            case .maxDuration: onEvent?(.maxDurationReached(clip))
            }
        } else {
            switch kind {
            case .interruption: onEvent?(.interruptedInvalid)
            case .mediaReset: onEvent?(.mediaServicesResetInvalid)
            case .maxDuration: onEvent?(.maxDurationInvalid)
            }
        }
    }

    private func handleEncodeError(for fileURL: URL) {
        guard isRecording, currentFileURL == fileURL else { return }
        cancelAndDelete()
        onEvent?(.encodeError)
    }

    private static func seconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> TimeInterval {
        let components = start.duration(to: end).components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }

    private static func defaultActivateSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
        try session.setActive(true)
    }

    private static func defaultDeactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func defaultMakeCapture(
        url: URL, settings: [String: Any], delegate: AudioRecorderDelegateProxy
    ) throws -> any VoiceAudioCapture {
        let avRecorder = try AVAudioRecorder(url: url, settings: settings)
        avRecorder.delegate = delegate
        avRecorder.isMeteringEnabled = true
        return SystemAudioCapture(recorder: avRecorder)
    }
}

@MainActor
private final class SystemAudioCapture: VoiceAudioCapture {
    private let recorder: AVAudioRecorder
    init(recorder: AVAudioRecorder) { self.recorder = recorder }
    func prepareToRecord() -> Bool { recorder.prepareToRecord() }
    func record() -> Bool { recorder.record() }
    func pause() { recorder.pause() }
    func stop() { recorder.stop() }
    func updateMeters() { recorder.updateMeters() }
    func averagePower(forChannel channelNumber: Int) -> Float { recorder.averagePower(forChannel: channelNumber) }
    func clearDelegate() { recorder.delegate = nil }
}
