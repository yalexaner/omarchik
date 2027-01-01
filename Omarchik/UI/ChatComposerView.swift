import PhotosUI
import SwiftUI
import UIKit

struct ChatComposerView: View {
    let session: ChatSession
    let store: ChatStore
    let diagnostics: any DiagnosticsSink
    let voiceController: VoiceDictationController
    var onOpenSettings: @MainActor () -> Void = {}

    @State private var text = ""
    @State private var images: [DraftImage] = []
    @State private var selection: [PhotosPickerItem] = []
    @State private var draftID = UUID()
    @State private var draftInstanceID = UUID()
    @State private var textRevision = 0
    @State private var sendError: String?
    @State private var importing = false
    @State private var pendingPastes = 0
    @State private var draftGeneration = 0
    @State private var micFocusResignToken = 0
    @State private var pendingSelectionRequest: VoiceSelectionRequest?
    @State private var draftTracking = VoiceDraftTracking()
    @State private var isComposerVisible = false
    @Namespace private var composerGlassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private let maximumDraftImages = 8

    var body: some View {
        let chat = store.chat(session.key)
        Group {
            if shouldShowComposer {
                composer(chat)
            } else {
                offlineFooter
            }
        }
        .background { composerBackdrop }
        .onAppear {
            isComposerVisible = true
            voiceController.handleViewAppear()
            commitReadyTranscriptIfPossible(sending: store.chat(session.key).sending)
        }
        .onDisappear {
            isComposerVisible = false
            voiceController.handleViewDisappear()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background { voiceController.handleSceneBackground() }
        }
        .onChange(of: voiceController.state) { _, newState in
            if newState.isRecordingBarVisible { collapseTrackedSelectionIfNeeded() }
            commitReadyTranscriptIfPossible(sending: store.chat(session.key).sending)
        }
        .onChange(of: chat.sending) { _, isSending in
            commitReadyTranscriptIfPossible(sending: isSending)
        }
        .onChange(of: selection) { _, selected in
            guard !selected.isEmpty, !importing else { return }
            Task { await importPhotos(selected) }
        }
        .modifier(VoiceDictationAlertModifier(voiceController: voiceController, onOpenSettings: onOpenSettings))
    }

    private var composerBackdrop: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [Color(.systemBackground).opacity(0), Color(.systemBackground).opacity(0.96)],
                startPoint: .top, endPoint: .bottom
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
            if voiceController.state.isRecordingBarVisible {
                VoiceRecordingBar(
                    state: voiceController.state,
                    samples: voiceController.waveformSamples,
                    elapsedSeconds: voiceController.elapsedSeconds,
                    onDiscard: { voiceController.requestDiscard() },
                    onFinish: { voiceController.finishRecordingAndTranscribe() }
                )
            } else {
                standardComposerRow(chat)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func standardComposerRow(_ chat: Chat) -> some View {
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

    private func messageField(_ chat: Chat) -> some View {
        let isIncognito = store.isIncognito(session.key)
        let micDisabled = chat.sending || voiceController.state != .idle || isIncognito
        return HStack(alignment: .bottom, spacing: 2) {
            PasteableTextView(
                text: Binding(get: { text }, set: { updateText($0, sending: chat.sending) }),
                acceptsEdits: !chat.sending,
                maximumImages: maximumDraftImages,
                resignFocusToken: draftGeneration &+ micFocusResignToken,
                selectionRequest: pendingSelectionRequest,
                selectionTracker: draftTracking.selectionTracker,
                onSelectionChange: { draftTracking.lastSelectionUTF16 = $0 },
                onPasteStart: {
                    pendingPastes += 1
                    return draftGeneration
                },
                onImages: { generation, data, overflowed, failedCount in
                    pendingPastes = max(0, pendingPastes - 1)
                    guard generation == draftGeneration else { return }
                    let sending = store.chat(session.key).sending
                    addImages(
                        data, origin: .paste, overflowed: overflowed, failedCount: failedCount, sending: sending
                    )
                }
            )
            Image(systemName: "mic")
                .font(.body.weight(.medium))
                .foregroundStyle(micDisabled ? .tertiary : .secondary)
                .accessibilityHidden(true)
                .frame(width: 40, height: 44)
                .overlay {
                    ComposerActionButton(label: "Dictate", isEnabled: !micDisabled, action: startVoiceDictation)
                }
                .contentShape(.rect)
                .accessibilityHint(isIncognito ? VoiceDictationController.incognitoDisabledNotice : "")
                .disabled(micDisabled)
        }
        .padding(.horizontal, 4)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder private func composerNotice(_ chat: Chat) -> some View {
        if voiceController.state.isRecordingBarVisible, chat.run != nil {
            VoiceStopResponsePill(canStop: composerState.canStop(stopping: chat.stopping)) {
                Task { await store.abort(session: session.key) }
            }
        }
        if case .failed(let clip, let error) = voiceController.state {
            VoiceFailedRecoveryBar(
                clip: clip,
                error: error,
                isSending: chat.sending,
                onRetry: { voiceController.retryTranscription() },
                onOpenSettings: onOpenSettings,
                onDiscard: { voiceController.requestDiscard() }
            )
        }
        let fallback = chat.messages.isEmpty ? nil : chat.historyError
        if let error = sendError ?? chat.error ?? chat.activeAbortError ?? voiceController.statusNotice ?? fallback {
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
            imageCount: images.count,
            hasActiveDictation: voiceController.state.isActiveDictation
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

    private func collapseTrackedSelectionIfNeeded() {
        guard let range = draftTracking.lastSelectionUTF16,
            range.location != NSNotFound, range.location >= 0, range.length > 0
        else { return }
        let collapsed = min(range.location + range.length, (text as NSString).length)
        draftTracking.lastSelectionUTF16 = NSRange(location: collapsed, length: 0)
    }

    private func startVoiceDictation() {
        let fallbackRange = NSRange(location: (text as NSString).length, length: 0)
        let anchor = VoiceInsertionAnchor(
            draftInstanceID: draftInstanceID,
            textRevision: textRevision,
            selectionUTF16: draftTracking.lastSelectionUTF16 ?? fallbackRange
        )
        micFocusResignToken &+= 1
        Task { await voiceController.startDictation(anchor: anchor) }
    }

    private func commitReadyTranscriptIfPossible(sending: Bool) {
        guard isComposerVisible, !sending, case .readyToInsert(_, let transcript) = voiceController.state else {
            return
        }
        let insertionRange = ChatComposerVoiceInsertion.resolveInsertionRange(
            anchor: voiceController.insertionAnchor,
            currentDraftInstanceID: draftInstanceID,
            currentTextRevision: textRevision,
            currentSelectionUTF16: draftTracking.lastSelectionUTF16,
            currentTextLengthUTF16: (text as NSString).length
        )
        let result = VoiceTextInsertion.insert(transcript, into: text, selectionUTF16: insertionRange)
        text = result.text
        textRevision &+= 1
        resetDraftID()
        draftTracking.lastSelectionUTF16 = result.selectionUTF16
        pendingSelectionRequest = draftTracking.makeSelectionRequest(selectionUTF16: result.selectionUTF16)
        voiceController.confirmInsertionCommitted()
    }

    private func updateText(_ value: String, sending: Bool) {
        guard text != value, !sending else { return }
        text = value
        textRevision &+= 1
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
                    textRevision &+= 1
                    draftGeneration += 1
                    draftTracking.lastSelectionUTF16 = NSRange(location: 0, length: 0)
                    resetDraftID()
                }
            case .ambiguous(let message): sendError = message
            case .staleConnection: sendError = GatewayError.disconnected.localizedDescription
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
