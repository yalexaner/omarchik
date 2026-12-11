import SwiftUI
import UIKit

struct SettingsSheet: View {
    let store: ChatStore
    let diagnostics: DiagnosticsFileWriter

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var token = ""
    @State private var issue: String?
    @State private var export: ExportItem?
    @State private var confirmClear = false
    @State private var confirmForget = false
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Gateway") {
                    TextField("Gateway URL", text: $address, prompt: Text("wss://example.tail0000.ts.net"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("Gateway Token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    LabeledContent("Status") {
                        Text(store.connectionState.label)
                            .multilineTextAlignment(.trailing)
                    }
                    if store.connectionState == .pairingPending {
                        Text("Approve this device on your Gateway with openclaw devices approve, then tap Retry.")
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
                        perform {
                            try await store.connect(address: address, token: token)
                            address = store.endpoint?.url.absoluteString ?? address
                        }
                    }
                    .disabled(busy || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if store.endpoint != nil {
                        Button("Forget / Re-pair", role: .destructive) { confirmForget = true }
                            .disabled(busy)
                    }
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
        .onAppear { address = store.endpoint?.url.absoluteString ?? "" }
        .onChange(of: store.connectionState) { _, state in
            if state == .connected { token = "" }
        }
        .sheet(item: $export) { item in ActivityView(url: item.url) }
        .confirmationDialog("Clear diagnostics logs?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear Logs", role: .destructive) { perform { try await diagnostics.clear() } }
                .disabled(busy)
        }
        .confirmationDialog("Forget this Gateway?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget / Re-pair", role: .destructive) {
                perform {
                    try await store.forget()
                    token = ""
                }
            }
            .disabled(busy)
        }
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
