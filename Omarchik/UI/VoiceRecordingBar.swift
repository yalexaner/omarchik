import Foundation
import SwiftUI
import UIKit

enum VoiceDurationFormat {
    static func format(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let minutes = clamped / 60
        let remainder = clamped % 60
        return "\(minutes):\(remainder < 10 ? "0" : "")\(remainder)"
    }
}

@MainActor
final class VoiceDraftTracking {
    var lastSelectionUTF16: NSRange?
    let selectionTracker = VoiceSelectionTokenTracker()
    private var nextSelectionToken = 0

    func makeSelectionRequest(selectionUTF16: NSRange) -> VoiceSelectionRequest {
        nextSelectionToken &+= 1
        return VoiceSelectionRequest(token: nextSelectionToken, selectionUTF16: selectionUTF16)
    }
}

enum ChatComposerVoiceInsertion {
    static func resolveInsertionRange(
        anchor: VoiceInsertionAnchor?,
        currentDraftInstanceID: UUID,
        currentTextRevision: Int,
        currentSelectionUTF16: NSRange?,
        currentTextLengthUTF16: Int
    ) -> NSRange {
        let textLength = max(0, currentTextLengthUTF16)
        if let anchor {
            let matches = anchor.draftInstanceID == currentDraftInstanceID && anchor.textRevision == currentTextRevision
            if matches, isValidRange(anchor.selectionUTF16, textLength: textLength) {
                return anchor.selectionUTF16
            }
        }
        if let currentSelectionUTF16, isValidCaret(currentSelectionUTF16, textLength: textLength) {
            return currentSelectionUTF16
        }
        return NSRange(location: textLength, length: 0)
    }

    private static func isValidRange(_ range: NSRange, textLength: Int) -> Bool {
        range.location != NSNotFound
            && range.location >= 0
            && range.length >= 0
            && range.location <= textLength
            && range.length <= textLength - range.location
    }

    private static func isValidCaret(_ range: NSRange, textLength: Int) -> Bool {
        range.length == 0 && isValidRange(range, textLength: textLength)
    }
}

struct VoiceRecordingBar: View {
    let state: VoiceDictationState
    let samples: [Float]
    let elapsedSeconds: TimeInterval
    let canTranscribeAndSend: Bool
    let glassNamespace: Namespace.ID
    let onDiscard: () -> Void
    let onFinish: @MainActor () -> Void
    let onTranscribeAndSend: @MainActor () -> Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button(action: onDiscard) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .accessibilityLabel("Discard recording")
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .glassEffectID("composerLeading", in: glassNamespace)

            centerPill
                .glassEffectID("composerCenter", in: glassNamespace)

            Group {
                if isTranscribing {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(canFinish ? .white : .secondary)
                }
            }
            .accessibilityHidden(true)
            .frame(width: 44, height: 44)
            .overlay {
                ComposerActionButton(
                    label: "Transcribe recording",
                    isEnabled: canFinish,
                    menuSpec: finishMenuSpec,
                    action: onFinish
                )
            }
            .contentShape(.circle)
            .glassEffect(finishGlass, in: .circle)
            .glassEffectID("composerAction", in: glassNamespace)
            .disabled(!canFinish)
        }
    }

    private var finishMenuSpec: ComposerActionMenuSpec? {
        guard canFinish else { return nil }
        return ComposerActionMenuSpec(
            title: "Transcribe & Send",
            systemImage: "arrow.up.circle.fill",
            isEnabled: canTranscribeAndSend,
            usesCircularPreview: true,
            action: onTranscribeAndSend
        )
    }

    private var isTranscribing: Bool {
        if case .transcribing = state { return true }
        return false
    }

    private var canFinish: Bool {
        switch state {
        case .recording, .pausedCaptured: true
        default: false
        }
    }

    private var finishGlass: Glass {
        canFinish || isTranscribing ? .regular.tint(.accentColor).interactive() : .regular.interactive()
    }

    private var displayedDuration: TimeInterval {
        if let clip = state.retainedClip { return clip.durationSeconds }
        return elapsedSeconds
    }

    private var centerPill: some View {
        HStack(spacing: 10) {
            switch state {
            case .recording:
                VoiceWaveformView(samples: samples, reduceMotion: reduceMotion)
                durationLabel(VoiceDurationFormat.format(displayedDuration))
            case .pausedForDiscardConfirm:
                Image(systemName: "pause.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Paused")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                durationLabel(VoiceDurationFormat.format(displayedDuration))
            case .pausedCaptured:
                Image(systemName: "waveform")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Captured · \(VoiceDurationFormat.format(displayedDuration))")
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 0)
            case .transcribing:
                Text("Transcribing…")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                durationLabel(VoiceDurationFormat.format(displayedDuration))
            default:
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 44)
        .glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
    }

    private func durationLabel(_ value: String) -> some View {
        Text(value)
            .font(.subheadline.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .fixedSize()
    }
}

private struct VoiceWaveformView: View {
    let samples: [Float]
    let reduceMotion: Bool

    var body: some View {
        if reduceMotion {
            HStack(spacing: 8) {
                Circle()
                    .fill(.red)
                    .frame(width: 8, height: 8)
                Text("Recording")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .accessibilityHidden(true)
        } else {
            GeometryReader { proxy in
                let barCount = max(12, min(40, Int(proxy.size.width / 5)))
                let tail = Array(samples.suffix(barCount))
                let padded = Array(repeating: Float(0.08), count: max(0, barCount - tail.count)) + tail
                HStack(alignment: .center, spacing: 2) {
                    ForEach(Array(padded.enumerated()), id: \.offset) { _, level in
                        let height = max(4, min(24, CGFloat(level) * 24))
                        Capsule()
                            .fill(.primary.opacity(0.75))
                            .frame(maxWidth: .infinity)
                            .frame(height: height)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .frame(height: 24)
            .accessibilityHidden(true)
        }
    }
}

struct VoiceStopResponsePill: View {
    let canStop: Bool
    let onStop: @MainActor () -> Void

    var body: some View {
        Label("Stop response", systemImage: "stop.fill")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .accessibilityHidden(true)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .overlay {
                ComposerActionButton(label: "Stop response", isEnabled: canStop, action: onStop)
            }
            .contentShape(.capsule)
            .glassEffect(.regular.tint(.red).interactive(), in: .capsule)
            .disabled(!canStop)
    }
}

struct VoiceFailedRecoveryBar: View {
    let clip: VoiceRecordingClip
    let error: VoiceTranscriptionError
    let isSending: Bool
    let onRetry: @MainActor () -> Void
    let onOpenSettings: @MainActor () -> Void
    let onDiscard: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(error.localizedDescription)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                Text("Saved clip · \(VoiceDurationFormat.format(clip.durationSeconds))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 4)
            if error.shouldOfferSettingsShortcut {
                Text("Settings")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityHidden(true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .overlay { ComposerActionButton(label: "Settings", isEnabled: true, action: onOpenSettings) }
                    .contentShape(.capsule)
                    .glassEffect(.regular.interactive(), in: .capsule)
            }
            Text("Retry")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(isSending ? Color.secondary : Color.white)
                .accessibilityHidden(true)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .overlay { ComposerActionButton(label: "Retry", isEnabled: !isSending, action: onRetry) }
                .contentShape(.capsule)
                .glassEffect(
                    isSending ? .regular.interactive() : .regular.tint(.accentColor).interactive(),
                    in: .capsule
                )
                .disabled(isSending)
            Button(action: onDiscard) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(.circle)
            }
            .accessibilityLabel("Discard failed recording")
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
    }
}

enum VoiceAlertCopy {
    static func title(for alert: VoiceDictationAlert?) -> String {
        switch alert {
        case .missingAPIKey: "Gemini API Key Required"
        case .microphonePermissionDenied: "Microphone Access Needed"
        case .discardConfirmation: "Discard recording?"
        case nil: ""
        }
    }

    static func message(for alert: VoiceDictationAlert?, durationSeconds: TimeInterval) -> String {
        switch alert {
        case .missingAPIKey: "Add your Gemini API key in Settings to use voice dictation."
        case .microphonePermissionDenied: "Allow microphone access for Omarchik in iOS Settings to dictate messages."
        case .discardConfirmation: "You’ve recorded \(VoiceDurationFormat.format(durationSeconds))."
        case nil: ""
        }
    }
}
