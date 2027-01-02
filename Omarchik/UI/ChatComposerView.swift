import PhotosUI
import SwiftUI
import UIKit

struct ChatComposerView: View {
    let session: ChatSession
    let store: ChatStore
    let diagnostics: any DiagnosticsSink
    let voiceController: VoiceDictationController
    var onOpenSettings: @MainActor () -> Void = {}

    @State var text = ""
    @State var images: [DraftImage] = []
    @State var selection: [PhotosPickerItem] = []
    @State var draftID = UUID()
    @State var draftInstanceID = UUID()
    @State var textRevision = 0
    @State var sendError: String?
    @State var importing = false
    @State var pendingPastes = 0
    @State var draftGeneration = 0
    @State var micFocusResignToken = 0
    @State var pendingSelectionRequest: VoiceSelectionRequest?
    @State var draftTracking = VoiceDraftTracking()
    @State var isComposerVisible = false
    @Namespace private var composerGlassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) var scenePhase

    let maximumDraftImages = ChatStore.maximumDraftImages

    var body: some View {
        let chat = store.chat(session.key)
        Group {
            if shouldShowComposer(chat) {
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
            claimUnsentDraftIfComposerEmpty()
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
            claimUnsentDraftIfComposerEmpty()
        }
        .onChange(of: chat.sending) { _, isSending in
            commitReadyTranscriptIfPossible(sending: isSending)
        }
        .onChange(of: chat.restorableDrafts) { _, _ in
            claimUnsentDraftIfComposerEmpty()
        }
        .onChange(of: text.isEmpty && images.isEmpty) { _, isEmpty in
            if isEmpty { claimUnsentDraftIfComposerEmpty() }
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
                        ForEach(images) { image in attachmentChip(image) }
                    }
                }
                .scrollIndicators(.hidden)
            }
            GlassEffectContainer(spacing: 8) {
                if voiceController.state.isRecordingBarVisible {
                    VoiceRecordingBar(
                        state: voiceController.state,
                        samples: voiceController.waveformSamples,
                        elapsedSeconds: voiceController.elapsedSeconds,
                        canTranscribeAndSend: canTranscribeAndSend(chat),
                        glassNamespace: composerGlassNamespace,
                        onDiscard: { voiceController.requestDiscard() },
                        onFinish: { voiceController.finishRecordingAndTranscribe() },
                        onTranscribeAndSend: { triggerTranscribeAndSend() }
                    )
                } else {
                    standardComposerRow(chat)
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: voiceController.state.isRecordingBarVisible)
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func standardComposerRow(_ chat: Chat) -> some View {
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
            .glassEffectID("composerLeading", in: composerGlassNamespace)
            .disabled(importing || images.count >= maximumDraftImages)
            messageField(chat)
                .glassEffectID("composerCenter", in: composerGlassNamespace)
            actionButton(chat)
        }
    }

    private func messageField(_ chat: Chat) -> some View {
        let isIncognito = store.isIncognito(session.key)
        let micDisabled = chat.sending || voiceController.state != .idle || isIncognito
        return HStack(alignment: .bottom, spacing: 2) {
            PasteableTextView(
                text: Binding(get: { text }, set: { updateText($0) }),
                acceptsEdits: true,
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
                    addImages(data, origin: .paste, overflowed: overflowed, failedCount: failedCount)
                }
            )
            Image(systemName: "mic")
                .font(.body.weight(.medium))
                .foregroundStyle(micDisabled ? .tertiary : .primary)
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
            VoiceStopResponsePill(canStop: composerState(chat).canStop(stopping: chat.stopping)) {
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
        ForEach(chat.restorableDrafts) { draft in
            RestorableDraftBar(
                draft: draft,
                canRetry: canRetryRestorableDraft(chat),
                onPrimaryAction: { handleRestorableDraftPrimaryAction(draft) },
                onDiscard: { store.discardRestorableDraft(draft.draftID, in: session.key) }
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

    func composerState(_ chat: Chat) -> ChatComposerPresentation {
        ChatComposerPresentation(
            connectionState: store.connectionState,
            isProbing: store.isProbing,
            reconnectGraceActive: store.reconnectGraceActive,
            text: text,
            imageCount: images.count,
            hasActiveDictation: voiceController.state.isActiveDictation,
            hasRestorableDrafts: !chat.restorableDrafts.isEmpty
        )
    }

    private func shouldShowComposer(_ chat: Chat) -> Bool { composerState(chat).shouldShowComposer }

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

    private func attachmentChip(_ image: DraftImage) -> some View {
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
        }
    }

    private func actionButton(_ chat: Chat) -> some View {
        let isRunning = chat.run != nil
        let presentation = composerState(chat)
        let enabled =
            isRunning
            ? presentation.canStop(stopping: chat.stopping)
            : presentation.canSend(sending: chat.sending, importing: importing, pendingPastes: pendingPastes)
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
                        submitCurrentDraft()
                    }
                }
            }
            .contentShape(.circle)
            .glassEffect(glass, in: .circle)
            .glassEffectID("composerAction", in: composerGlassNamespace)
            .disabled(!enabled)
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: isRunning)
    }
}
