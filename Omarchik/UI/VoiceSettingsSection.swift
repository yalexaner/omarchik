import SwiftUI
import UIKit

struct VoiceSettingsSection: View {
    @Bindable var preferences: VoicePreferencesStore

    @State private var apiKeyDraft = ""
    @State private var keyIssue: String?
    @State private var confirmClearKey = false

    var body: some View {
        Section {
            SecureField("Gemini API Key", text: $apiKeyDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            LabeledContent("API Key") {
                Text(preferences.hasAPIKey ? "Saved" : "Not set")
                    .foregroundStyle(preferences.hasAPIKey ? .primary : .secondary)
            }
            if let error = keyIssue ?? preferences.credentialError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            Button("Save Key") { saveKey() }
                .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if preferences.hasAPIKey {
                Button("Clear Key", role: .destructive) { confirmClearKey = true }
            }

            // MARK: - Provisional evaluation controls

            Toggle("Smart Cleanup", isOn: $preferences.smartCleanup)
            Text("Removes fillers and fixes punctuation (SMART mode). Turn off for literal transcription.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            TextField(
                "Custom Vocabulary",
                text: $preferences.customVocabulary,
                prompt: Text("Comma or line-separated terms"),
                axis: .vertical
            )
            .lineLimit(2...4)
            .autocorrectionDisabled()
        } header: {
            Text("Voice Dictation")
        } footer: {
            Text(
                "Recorded audio and optional custom vocabulary are sent directly to Google Gemini "
                    + "(gemini-transcribe-1) with store: false. Message drafts and photo attachments are never sent."
            )
        }
        .confirmationDialog("Clear Gemini API key?", isPresented: $confirmClearKey, titleVisibility: .visible) {
            Button("Clear Key", role: .destructive) { clearKey() }
        }
    }

    private func saveKey() {
        keyIssue = nil
        do {
            try preferences.saveAPIKey(apiKeyDraft)
            apiKeyDraft = ""
        } catch {
            keyIssue = error.localizedDescription
        }
    }

    private func clearKey() {
        keyIssue = nil
        do {
            try preferences.clearAPIKey()
            apiKeyDraft = ""
        } catch {
            keyIssue = error.localizedDescription
        }
    }
}

struct VoiceDictationAlertModifier: ViewModifier {
    let voiceController: VoiceDictationController
    let onOpenSettings: @MainActor () -> Void

    func body(content: Content) -> some View {
        content.alert(
            VoiceAlertCopy.title(for: voiceController.activeAlert),
            isPresented: Binding(
                get: { voiceController.activeAlert != nil },
                set: { if !$0 { dismissAlert() } }
            )
        ) {
            alertActions
        } message: {
            Text(
                VoiceAlertCopy.message(
                    for: voiceController.activeAlert,
                    durationSeconds: voiceController.state.retainedClip?.durationSeconds
                        ?? voiceController.elapsedSeconds
                )
            )
        }
    }

    @ViewBuilder private var alertActions: some View {
        switch voiceController.activeAlert {
        case .missingAPIKey:
            Button("Open Settings") {
                voiceController.activeAlert = nil
                onOpenSettings()
            }
            Button("Cancel", role: .cancel) { voiceController.activeAlert = nil }
        case .microphonePermissionDenied:
            Button("Open Settings") {
                voiceController.activeAlert = nil
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) { voiceController.activeAlert = nil }
        case .discardConfirmation:
            Button("Discard", role: .destructive) { voiceController.confirmDiscard() }
            Button("Continue", role: .cancel) { voiceController.continueAfterDiscardCancel() }
        case nil:
            EmptyView()
        }
    }

    private func dismissAlert() {
        if voiceController.activeAlert == .discardConfirmation {
            voiceController.continueAfterDiscardCancel()
        } else {
            voiceController.activeAlert = nil
        }
    }
}
