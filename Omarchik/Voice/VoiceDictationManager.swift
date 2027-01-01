import AVFoundation
import Foundation
import UIKit

struct VoiceRecordingClip: Equatable, Sendable {
    let url: URL
    let durationSeconds: TimeInterval
    let byteCount: Int

    var durationMilliseconds: Int64 { Int64((durationSeconds * 1_000).rounded()) }
}

enum VoicePermissionStatus: Equatable, Sendable { case undetermined, granted, denied }

enum VoiceRecorderError: Error, Equatable, Sendable, LocalizedError {
    case permissionDenied
    case recordingTooShort
    case audioUnavailable
    case captureFailed
    case fileProtectionFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied: "Microphone access is required for voice dictation."
        case .recordingTooShort: "Recording too short."
        case .audioUnavailable: "Recording could not be saved."
        case .captureFailed: "Could not start audio recording."
        case .fileProtectionFailed: "Could not protect the temporary recording file."
        }
    }
}

enum VoiceRecorderEvent: Equatable, Sendable {
    case meterLevel(Float, elapsedSeconds: TimeInterval)
    case interruptedFinalized(VoiceRecordingClip)
    case interruptedInvalid
    case mediaServicesResetFinalized(VoiceRecordingClip)
    case mediaServicesResetInvalid
    case maxDurationReached(VoiceRecordingClip)
    case maxDurationInvalid
    case encodeError
    case routeChanged
}

@MainActor
protocol VoiceRecorderProtocol: AnyObject {
    var onEvent: ((VoiceRecorderEvent) -> Void)? { get set }
    var isRecording: Bool { get }
    var isPaused: Bool { get }
    var currentElapsedSeconds: TimeInterval { get }

    func recordPermission() -> VoicePermissionStatus
    func requestRecordPermission() async -> Bool
    func startRecording() throws
    func pauseRecording() -> TimeInterval
    func resumeRecording() -> Bool
    func stopAndFinalize() throws -> VoiceRecordingClip
    func cancelAndDelete()
    func deleteClipFile(at url: URL)
}

@MainActor
protocol VoiceAudioCapture: AnyObject {
    func prepareToRecord() -> Bool
    func record() -> Bool
    func pause()
    func stop()
    func updateMeters()
    func averagePower(forChannel channelNumber: Int) -> Float
    func clearDelegate()
}

final class AudioRecorderDelegateProxy: NSObject, AVAudioRecorderDelegate, @unchecked Sendable {
    private let onError: @Sendable () -> Void
    init(onError: @escaping @Sendable () -> Void) { self.onError = onError }
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) { triggerEncodeError() }
    func triggerEncodeError() { onError() }
}

struct VoiceInsertionAnchor: Equatable, Sendable {
    let draftInstanceID: UUID
    let textRevision: Int
    let selectionUTF16: NSRange
}

enum VoiceDictationAlert: Equatable, Sendable {
    case missingAPIKey
    case microphonePermissionDenied
    case discardConfirmation
}

enum VoiceDictationState: Equatable, Sendable {
    case idle
    case requestingPermission
    case recording
    case pausedForDiscardConfirm
    case pausedCaptured(clip: VoiceRecordingClip)
    case transcribing(clip: VoiceRecordingClip)
    case readyToInsert(clip: VoiceRecordingClip, transcript: String)
    case failed(clip: VoiceRecordingClip, error: VoiceTranscriptionError)

    var isActiveDictation: Bool { self != .idle }

    var isRecordingBarVisible: Bool {
        switch self {
        case .recording, .pausedForDiscardConfirm, .pausedCaptured, .transcribing: true
        case .idle, .requestingPermission, .readyToInsert, .failed: false
        }
    }

    var retainedClip: VoiceRecordingClip? {
        switch self {
        case .pausedCaptured(let clip), .transcribing(let clip), .readyToInsert(let clip, _), .failed(let clip, _):
            clip
        case .idle, .requestingPermission, .recording, .pausedForDiscardConfirm:
            nil
        }
    }
}

enum VoiceScenePhase: Equatable, Sendable {
    case active
    case inactive
    case background
}

struct VoiceDictationScope: Hashable, Sendable {
    let connectionVersion: UUID
    let sessionKey: String
}

@MainActor
final class VoiceIdleTimerLease {
    static let shared = VoiceIdleTimerLease()

    private let getDisabled: () -> Bool
    private let setDisabled: (Bool) -> Void
    private var activeTokens: Set<AnyHashable> = []
    private var savedBaseline: Bool?

    init(
        getDisabled: @escaping () -> Bool = { UIApplication.shared.isIdleTimerDisabled },
        setDisabled: @escaping (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
    ) {
        self.getDisabled = getDisabled
        self.setDisabled = setDisabled
    }

    func acquire(for token: AnyHashable) {
        guard activeTokens.insert(token).inserted else { return }
        if savedBaseline == nil {
            savedBaseline = getDisabled()
            setDisabled(true)
        }
    }

    func release(for token: AnyHashable) {
        guard activeTokens.remove(token) != nil else { return }
        guard activeTokens.isEmpty, let baseline = savedBaseline else { return }
        savedBaseline = nil
        setDisabled(baseline)
    }
}

@MainActor
final class VoiceDictationManager {
    private let preferences: VoicePreferencesStore
    private let transcriptionClient: any VoiceTranscriptionClient
    private let diagnostics: any DiagnosticsSink
    private let makeRecorder: () -> any VoiceRecorderProtocol
    private let idleTimerLease: VoiceIdleTimerLease
    private var controllers: [VoiceDictationScope: VoiceDictationController] = [:]
    private var currentConnectionVersion: UUID
    private var incognitoSessions: Set<String> = []
    private var scenePhase: VoiceScenePhase = .active

    init(
        preferences: VoicePreferencesStore,
        transcriptionClient: any VoiceTranscriptionClient = GeminiTranscribeClient(),
        diagnostics: any DiagnosticsSink = SilentDiagnostics(),
        initialConnectionVersion: UUID = UUID(),
        makeRecorder: @escaping () -> any VoiceRecorderProtocol = { VoiceAudioRecorder() },
        idleTimerLease: VoiceIdleTimerLease = .shared
    ) {
        self.preferences = preferences
        self.transcriptionClient = transcriptionClient
        self.diagnostics = diagnostics
        self.currentConnectionVersion = initialConnectionVersion
        self.makeRecorder = makeRecorder
        self.idleTimerLease = idleTimerLease
    }

    func controller(
        for sessionKey: String, connectionVersion: UUID, isIncognito: @escaping () -> Bool
    ) -> VoiceDictationController {
        let scope = VoiceDictationScope(connectionVersion: connectionVersion, sessionKey: sessionKey)
        if let existing = controllers[scope] { return existing }
        let controller = VoiceDictationController(
            recorder: makeRecorder(),
            transcriptionClient: transcriptionClient,
            preferences: preferences,
            diagnostics: diagnostics,
            isIncognito: { [weak self] in
                (self?.incognitoSessions.contains(sessionKey) ?? false) || isIncognito()
            },
            scenePhase: { [weak self] in self?.scenePhase ?? .background },
            isScopeActive: { [weak self] in self?.currentConnectionVersion == connectionVersion },
            onRecordingActiveChange: { [weak self] active in
                guard let self else { return }
                if active { self.idleTimerLease.acquire(for: scope) } else { self.idleTimerLease.release(for: scope) }
            }
        )
        if connectionVersion == currentConnectionVersion {
            controllers[scope] = controller
        }
        return controller
    }

    func resetConnectionScope(to newConnectionVersion: UUID) {
        currentConnectionVersion = newConnectionVersion
        incognitoSessions.removeAll()
        let staleScopes = controllers.keys.filter { $0.connectionVersion != newConnectionVersion }
        for scope in staleScopes {
            controllers.removeValue(forKey: scope)?.invalidateAndPurge()
            idleTimerLease.release(for: scope)
        }
    }

    func recordIncognitoSessions(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        incognitoSessions.formUnion(keys)
        for (scope, controller) in controllers where keys.contains(scope.sessionKey) {
            controller.purgeForIncognito()
        }
    }

    func handleScenePhase(_ phase: VoiceScenePhase) {
        scenePhase = phase
        switch phase {
        case .active:
            for controller in controllers.values { controller.handleSceneActive() }
        case .inactive:
            break
        case .background:
            for controller in controllers.values { controller.handleSceneBackground() }
        }
    }

    static func makeInert(initialConnectionVersion: UUID = UUID()) -> VoiceDictationManager {
        let defaults = UserDefaults(suiteName: "omarchik.voice.inert") ?? .standard
        let preferences = VoicePreferencesStore(
            credentials: InertVoiceCredentials(), defaults: defaults, eagerLoad: false
        )
        return VoiceDictationManager(
            preferences: preferences,
            transcriptionClient: InertVoiceTranscriptionClient(),
            diagnostics: SilentDiagnostics(),
            initialConnectionVersion: initialConnectionVersion,
            makeRecorder: { InertVoiceRecorder() },
            idleTimerLease: VoiceIdleTimerLease(getDisabled: { false }, setDisabled: { _ in })
        )
    }
}

private struct InertVoiceCredentials: CredentialStore {
    func prepareInstall() throws {}
    func read(_ account: String) throws -> Data? { nil }
    func save(_ data: Data, account: String) throws {}
    func remove(_ account: String) throws {}
}

private struct InertVoiceTranscriptionClient: VoiceTranscriptionClient {
    func transcribe(
        audioFileURL: URL, durationMilliseconds: Int64, apiKey: String, options: VoiceTranscriptionOptions
    ) async throws -> String {
        throw VoiceTranscriptionError.missingAPIKey
    }
}

@MainActor
private final class InertVoiceRecorder: VoiceRecorderProtocol {
    var onEvent: ((VoiceRecorderEvent) -> Void)?
    let isRecording = false
    let isPaused = false
    let currentElapsedSeconds: TimeInterval = 0
    func recordPermission() -> VoicePermissionStatus { .denied }
    func requestRecordPermission() async -> Bool { false }
    func startRecording() throws { throw VoiceRecorderError.permissionDenied }
    func pauseRecording() -> TimeInterval { 0 }
    func resumeRecording() -> Bool { false }
    func stopAndFinalize() throws -> VoiceRecordingClip { throw VoiceRecorderError.audioUnavailable }
    func cancelAndDelete() {}
    func deleteClipFile(at url: URL) {}
}
