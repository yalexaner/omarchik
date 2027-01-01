import SwiftUI
import UIKit

struct SettingsCredentialsDraft: Equatable {
    struct Submission: Equatable {
        let address: String
        let token: String
        fileprivate let revision: Int
    }

    var address = "" {
        didSet {
            if address != oldValue { revision &+= 1 }
        }
    }

    var token = "" {
        didSet {
            if token != oldValue { revision &+= 1 }
        }
    }

    private(set) var revision = 0

    init(address: String = "", token: String = "") {
        self.address = address
        self.token = token
    }

    mutating func syncInitialAddress(_ value: String) {
        address = value
    }

    func beginSubmission() -> Submission {
        Submission(address: address, token: token, revision: revision)
    }

    mutating func completeSubmission(_ submission: Submission, resolvedAddress: String?) {
        guard revision == submission.revision else { return }
        address = resolvedAddress ?? submission.address
        token = ""
    }
}

struct SettingsSheet: View {
    let store: ChatStore
    let diagnostics: DiagnosticsFileWriter
    var voicePreferences: VoicePreferencesStore?

    @Environment(\.dismiss) private var dismiss
    @State private var draft = SettingsCredentialsDraft()
    @State private var issue: String?
    @State private var export: ExportItem?
    @State private var confirmClear = false
    @State private var confirmForget = false
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Gateway") {
                    TextField("Gateway URL", text: $draft.address, prompt: Text("wss://example.tail0000.ts.net"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .disabled(busy)
                    SecureField("Gateway Token", text: $draft.token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(busy)
                    LabeledContent("Status") {
                        Text(store.connectionState.label)
                            .multilineTextAlignment(.trailing)
                    }
                    if store.connectionState == .pairingPending {
                        Text("Approve this device on your Gateway with openclaw devices approve, then tap Retry.")
                            .foregroundStyle(.secondary)
                    } else if store.connectionState == .scopeUpgradeRequired {
                        Text(
                            "Enter your Gateway Token and tap Connect to upgrade permissions without re-pairing. "
                                + "If the Gateway requests approval, approve this device and tap Retry."
                        )
                        .foregroundStyle(.secondary)
                    }
                    if let issue {
                        Text(issue)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if store.connectionState == .pairingPending {
                        Button("Retry") { perform { await store.retry() } }
                            .disabled(busy)
                    }
                    Button("Connect") {
                        let submission = draft.beginSubmission()
                        perform {
                            try await store.connect(address: submission.address, token: submission.token)
                            draft.completeSubmission(submission, resolvedAddress: store.endpoint?.url.absoluteString)
                        }
                    }
                    .disabled(connectDisabled)
                    if store.endpoint != nil {
                        Button("Forget / Re-pair", role: .destructive) { confirmForget = true }
                            .disabled(busy)
                    }
                }
                if let voicePreferences {
                    VoiceSettingsSection(preferences: voicePreferences)
                }
                Section("Diagnostics") {
                    Button("Export Logs", systemImage: "square.and.arrow.up") {
                        perform {
                            export = ExportItem(url: try await DiagnosticsExport.makeFile(from: diagnostics))
                        }
                    }
                    .disabled(busy)
                    Button("Clear Logs", systemImage: "trash", role: .destructive) { confirmClear = true }
                        .disabled(busy)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { draft.syncInitialAddress(store.endpoint?.url.absoluteString ?? "") }
        .sheet(item: $export) { item in ActivityView(url: item.url) }
        .confirmationDialog("Clear diagnostics logs?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear Logs", role: .destructive) { perform { try await diagnostics.clear() } }
                .disabled(busy)
        }
        .confirmationDialog("Forget this Gateway?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget / Re-pair", role: .destructive) {
                perform {
                    try await store.forget()
                    draft.token = ""
                }
            }
            .disabled(busy)
        }
    }

    private var connectDisabled: Bool {
        if busy || draft.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return store.requiresBootstrapToken(for: draft.address)
            && draft.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func perform(_ action: @MainActor @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do { try await action() } catch { issue = error.localizedDescription }
        }
    }
}

private struct ExportItem: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct ActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
