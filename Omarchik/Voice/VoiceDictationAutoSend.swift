import Foundation

extension VoiceDictationController {
    var isSceneActive: Bool { scenePhase() == .active }

    var hasPendingAutoSend: Bool {
        autoSendAttemptID != nil && autoSendAttemptID == activeAttemptID
    }

    func disarmAutoSend() {
        autoSendAttemptID = nil
    }

    func consumeAutoSendIntentForReadyTranscript() -> Bool {
        guard case .readyToInsert = state else { return false }
        let matches = autoSendAttemptID != nil && autoSendAttemptID == activeAttemptID
        autoSendAttemptID = nil
        return matches
    }

    func log(
        _ phase: DiagnosticEvent.VoicePhase, clip: VoiceRecordingClip? = nil,
        durationMilliseconds: Int64? = nil, error: DiagnosticEvent.VoiceErrorCategory? = nil
    ) {
        let payload = DiagnosticEvent.VoiceDiagnostic(
            phase: phase, durationMilliseconds: clip?.durationMilliseconds ?? durationMilliseconds,
            audioBytes: clip?.byteCount, error: error
        )
        diagnostics.record(.voice(payload))
    }

    static func milliseconds(_ seconds: TimeInterval) -> Int64 { Int64((seconds * 1_000).rounded()) }
}
