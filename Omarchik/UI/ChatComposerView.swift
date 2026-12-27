import PhotosUI
import SwiftUI

struct ChatComposerView: View {
    let session: ChatSession
    let store: ChatStore
    let diagnostics: any DiagnosticsSink

    @State private var text = ""
    @State private var images: [DraftImage] = []
    @State private var selection: [PhotosPickerItem] = []
    @State private var draftID = UUID()
    @State private var sendError: String?
    @State private var importing = false
    @State private var pendingPastes = 0
    @State private var draftGeneration = 0
    @Namespace private var composerGlassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let maximumDraftImages = 8

    var body: some View {
        Group {
            if shouldShowComposer {
                composer(store.chat(session.key))
            } else {
                offlineFooter
            }
        }
        .background { composerBackdrop }
        .onChange(of: selection) { _, selected in
            guard !selected.isEmpty, !importing else { return }
            Task { await importPhotos(selected) }
        }
    }

    private var composerBackdrop: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [Color(.systemBackground).opacity(0), Color(.systemBackground).opacity(0.96)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 18)
            Color(.systemBackground)
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func composer(_ chat: Chat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            composerNotice(chat)
            if !images.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(images) { image in attachmentChip(image, sending: chat.sending) }
                    }
                }
                .scrollIndicators(.hidden)
            }
            GlassEffectContainer(spacing: 8) {
                HStack(alignment: .bottom, spacing: 8) {
                    PhotosPicker(
                        selection: $selection, maxSelectionCount: max(1, maximumDraftImages - images.count),
                        matching: .images
                    ) {
                        Image(systemName: "photo")
                            .font(.body.weight(.medium))
                            .frame(width: 44, height: 44)
                            .contentShape(.circle)
                    }
                    .accessibilityLabel("Add Photos")
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .disabled(importing || chat.sending || images.count >= maximumDraftImages)
                    messageField(chat)
                    actionButton(chat)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func messageField(_ chat: Chat) -> some View {
        PasteableTextView(
            text: Binding(get: { text }, set: { updateText($0, sending: chat.sending) }),
            acceptsEdits: !chat.sending,
            maximumImages: maximumDraftImages,
            resignFocusToken: draftGeneration,
            onPasteStart: {
                pendingPastes += 1
                return draftGeneration
            },
            onImages: { generation, data, overflowed, failedCount in
                pendingPastes = max(0, pendingPastes - 1)
                guard generation == draftGeneration else { return }
                let sending = store.chat(session.key).sending
                addImages(data, origin: .paste, overflowed: overflowed, failedCount: failedCount, sending: sending)
            }
        )
        .padding(.horizontal, 4)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder private func composerNotice(_ chat: Chat) -> some View {
        let fallback = chat.messages.isEmpty ? nil : chat.historyError
        if let error = sendError ?? chat.error ?? chat.activeAbortError ?? fallback {
            Text(error)
                .font(.footnote)
                .foregroundStyle(.red)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
        }
    }

    private var composerState: ChatComposerPresentation {
        ChatComposerPresentation(
            connectionState: store.connectionState,
            isProbing: store.isProbing,
            reconnectGraceActive: store.reconnectGraceActive,
            text: text,
            imageCount: images.count
        )
    }

    private var shouldShowComposer: Bool { composerState.shouldShowComposer }

    private var offlineFooter: some View {
        Text("Offline · Read-only")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
    }

    private func attachmentChip(_ image: DraftImage, sending: Bool) -> some View {
        ZStack(alignment: .topTrailing) {
            Thumbnail(data: image.data, pixels: 144)
                .scaledToFill()
                .frame(width: 62, height: 62)
                .clipShape(.rect(cornerRadius: 10))
            Button("Remove Attachment", systemImage: "xmark.circle.fill") {
                images.removeAll { $0.id == image.id }
                resetDraftID()
            }
            .labelStyle(.iconOnly)
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .black.opacity(0.72))
            .buttonStyle(.plain)
            .padding(3)
            .disabled(sending)
        }
    }

    private func actionButton(_ chat: Chat) -> some View {
        let isRunning = chat.run != nil
        let enabled =
            isRunning
            ? composerState.canStop(stopping: chat.stopping)
            : composerState.canSend(sending: chat.sending, importing: importing, pendingPastes: pendingPastes)
        let glass: Glass =
            if isRunning {
                .regular.tint(.red).interactive()
            } else if enabled {
                .regular.tint(.accentColor).interactive()
            } else {
                .regular.interactive()
            }

        return Image(systemName: isRunning ? "stop.fill" : "arrow.up")
            .font(.body.weight(.semibold))
            .foregroundStyle(isRunning || enabled ? .white : .secondary)
            .contentTransition(.identity)
            .accessibilityHidden(true)
            .frame(width: 44, height: 44)
            .overlay {
                ComposerActionButton(label: isRunning ? "Stop" : "Send", isEnabled: enabled) {
                    if isRunning {
                        Task { await store.abort(session: session.key) }
                    } else {
                        Task { await send() }
                    }
                }
            }
            .contentShape(.circle)
            .glassEffect(glass, in: .circle)
            .glassEffectID("composerAction", in: composerGlassNamespace)
            .disabled(!enabled)
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: isRunning)
    }

    private var canSend: Bool {
        composerState.canSend(sending: false, importing: false, pendingPastes: 0)
    }

    private func updateText(_ value: String, sending: Bool) {
        guard text != value, !sending else { return }
        text = value
        resetDraftID()
    }

    private func resetDraftID() {
        draftID = UUID()
        sendError = nil
    }

    private func send() async {
        guard canSend, !importing, pendingPastes == 0, !store.chat(session.key).sending else { return }
        sendError = nil
        let submittedDraftID = draftID
        do {
            let outcome = try await store.send(text: text, images: images, id: submittedDraftID, to: session.key)
            switch outcome {
            case .accepted:
                if draftID == submittedDraftID {
                    text = ""
                    images = []
                    draftGeneration += 1
                    resetDraftID()
                }
            case .ambiguous(let message):
                sendError = message
            case .staleConnection:
                sendError = GatewayError.disconnected.localizedDescription
            }
        } catch {
            sendError = error.localizedDescription
        }
    }

    private func addImages(
        _ data: [Data], origin: ChatAttachment.Origin, overflowed: Bool = false, failedCount: Int = 0, sending: Bool
    ) {
        guard !sending else { return }
        let capacity = maximumDraftImages - images.count
        let accepted = data.prefix(capacity)
        for bytes in accepted {
            diagnostics.record(.media(origin, .selected, width: 0, height: 0, bytes: bytes.count))
            images.append(DraftImage(data: bytes, origin: origin))
        }
        if !accepted.isEmpty { resetDraftID() }
        if data.isEmpty || failedCount > 0 {
            diagnostics.record(.media(origin, .rejected, width: 0, height: 0, bytes: 0))
        }
        if data.isEmpty {
            sendError = "No readable image was provided."
        } else if data.count > capacity || overflowed {
            let limit = "You can attach up to \(maximumDraftImages) images."
            sendError = failedCount > 0 ? "Some pasted images couldn’t be read. \(limit)" : limit
        } else if failedCount > 0 {
            sendError = "Some pasted images couldn’t be read."
        }
    }

    private func importPhotos(_ selected: [PhotosPickerItem]) async {
        importing = true
        defer {
            selection = []
            importing = false
        }
        var result: [Data] = []
        for item in selected {
            if let data = try? await item.loadTransferable(type: Data.self) { result.append(data) }
        }
        addImages(result, origin: .file, sending: store.chat(session.key).sending)
        if !result.isEmpty, result.count < selected.count { sendError = "Some selected photos couldn’t be opened." }
    }
}

private struct ComposerActionButton: UIViewRepresentable {
    let label: String
    let isEnabled: Bool
    let action: @MainActor () -> Void

    final class Coordinator: NSObject {
        var action: @MainActor () -> Void
        init(action: @escaping @MainActor () -> Void) { self.action = action }
        @MainActor @objc func handleTap() { action() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.backgroundColor = .clear
        button.addTarget(context.coordinator, action: #selector(Coordinator.handleTap), for: .primaryActionTriggered)
        button.accessibilityLabel = label
        button.isEnabled = isEnabled
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.action = action
        button.accessibilityLabel = label
        button.isEnabled = isEnabled
    }
}

struct ChatComposerPresentation: Equatable, Sendable {
    let connectionState: ConnectionState
    var isProbing = false
    var reconnectGraceActive = false
    var text = ""
    var imageCount = 0

    var shouldShowComposer: Bool {
        connectionState == .connected || reconnectGraceActive || !text.isEmpty || imageCount > 0
    }

    func canSend(sending: Bool = false, importing: Bool = false, pendingPastes: Int = 0) -> Bool {
        guard connectionState == .connected, !isProbing, !sending, !importing, pendingPastes == 0 else {
            return false
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || imageCount > 0
    }

    func canStop(stopping: Bool = false) -> Bool {
        connectionState == .connected && !isProbing && !stopping
    }
}
