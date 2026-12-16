import PhotosUI
import SwiftUI

struct ChatView: View {
    let session: ChatSession
    let store: ChatStore
    let diagnostics: any DiagnosticsSink

    @State private var text = ""
    @State private var images: [DraftImage] = []
    @State private var selection: [PhotosPickerItem] = []
    @State private var draftID = UUID()
    @State private var followTail = true
    @State private var sendError: String?
    @State private var importing = false
    @State private var pendingPastes = 0
    @State private var draftGeneration = 0
    @State private var presentedImage: PresentedChatImage?

    private let tail = "transcript-tail"
    private let maximumDraftImages = 8

    var body: some View {
        let chat = store.chat(session.key)
        let timeline = ChatTimelineBuilder.build(
            messages: chat.messages, activeRun: chat.run, finishedReplies: chat.finishedReplies
        )
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if chat.olderPage != nil {
                        Button("Load Earlier Messages") { Task { await store.loadOlderMessages(session.key) } }
                            .disabled(chat.loading)
                            .frame(maxWidth: .infinity)
                    }
                    if timeline.isEmpty {
                        emptyTranscript(chat)
                    }
                    ForEach(timeline) { item in
                        timelineRow(item)
                    }
                    Color.clear.frame(height: 1).id(tail)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await store.refreshChat(session.key) }
            .onScrollGeometryChange(for: Bool.self) {
                $0.contentSize.height - $0.visibleRect.maxY < 120
            } action: { _, nearTail in
                followTail = nearTail
            }
            .onChange(of: timeline.last?.id) { _, _ in scrollToTail(proxy) }
            .onChange(of: chat.messages.last?.id) { _, _ in scrollToTail(proxy) }
            .onChange(of: chat.run) { _, _ in scrollToTail(proxy) }
            .onChange(of: chat.finishedReplies) { _, _ in scrollToTail(proxy) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if shouldShowComposer {
                composer(chat)
            } else {
                offlineFooter
            }
        }
        .navigationTitle(session.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.connectionBannerState != .hidden {
                ToolbarItem(placement: .topBarTrailing) {
                    ConnectionStatusPill(state: store.connectionBannerState)
                }
            }
        }
        .task(id: session.key) { await store.open(session.key) }
        .onChange(of: session.key) { _, _ in draftGeneration += 1 }
        .onDisappear { store.close(session.key) }
        .onChange(of: selection) { _, selected in
            guard !selected.isEmpty, !importing else { return }
            Task { await importPhotos(selected) }
        }
        .fullScreenCover(item: $presentedImage) { FullScreenChatImage(image: $0) }
    }

    @ViewBuilder private func emptyTranscript(_ chat: Chat) -> some View {
        if chat.loading {
            ProgressView().frame(maxWidth: .infinity)
        } else if let problem = chat.historyError {
            ContentUnavailableView {
                Label("Couldn’t load the conversation", systemImage: "exclamationmark.bubble")
            } description: {
                Text(problem)
            } actions: {
                Button("Try Again") { Task { await store.refreshChat(session.key) } }
            }
        } else {
            ContentUnavailableView("Start the conversation", systemImage: "text.bubble")
        }
    }

    @ViewBuilder private func timelineRow(_ item: ChatTimelineItem) -> some View {
        let connected = store.connectionState == .connected
        let imageLoader: (String, String, GatewayImageVariant) async throws -> Data = { source, messageID, variant in
            try await store.image(source, sessionKey: session.key, messageID: messageID, variant: variant)
        }
        switch item {
        case .user(_, let message):
            UserMessageView(
                message: message, isConnected: connected,
                loadImage: imageLoader, onOpenImage: { presentedImage = $0 }
            )
        case .assistantTurn(let turn):
            AssistantTurnView(
                turn: turn, isConnected: connected,
                loadImage: imageLoader, onOpenImage: { presentedImage = $0 }
            )
        case .standalone(_, let message):
            StandaloneMessageView(
                message: message, isConnected: connected,
                loadImage: imageLoader, onOpenImage: { presentedImage = $0 }
            )
        }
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
            isEditable: !chat.sending,
            maximumImages: maximumDraftImages,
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
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
        .overlay(alignment: .topLeading) {
            if text.isEmpty {
                Text("Message")
                    .foregroundStyle(.secondary)
                    .padding(.leading, 14)
                    .padding(.top, 10)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .disabled(chat.sending)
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

    @ViewBuilder private func actionButton(_ chat: Chat) -> some View {
        if chat.run != nil {
            let stopEnabled = composerState.canStop(stopping: chat.stopping)
            Button {
                Task { await store.abort(session: session.key) }
            } label: {
                Image(systemName: "stop.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .accessibilityLabel("Stop")
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(.red).interactive(), in: .circle)
            .disabled(!stopEnabled)
        } else {
            let enabled = composerState.canSend(
                sending: chat.sending, importing: importing, pendingPastes: pendingPastes
            )
            Button {
                Task { await send() }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(enabled ? .white : .secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .accessibilityLabel("Send")
            .buttonStyle(.plain)
            .glassEffect(
                enabled ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                in: .circle
            )
            .disabled(!enabled)
        }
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
        do {
            try await store.send(text: text, images: images, id: draftID, to: session.key)
            text = ""
            images = []
            draftGeneration += 1
            resetDraftID()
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

    private func scrollToTail(_ proxy: ScrollViewProxy) {
        if followTail { proxy.scrollTo(tail, anchor: .bottom) }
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
