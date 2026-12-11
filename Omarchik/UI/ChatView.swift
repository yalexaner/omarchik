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

    private let tail = "transcript-tail"
    private let maximumDraftImages = 8

    var body: some View {
        let chat = store.chat(session.key)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if chat.nextOffset != nil {
                        Button("Load Earlier Messages") { Task { await store.loadOlderMessages(session.key) } }
                            .disabled(chat.loading)
                            .frame(maxWidth: .infinity)
                    }
                    if chat.messages.isEmpty && chat.run == nil && chat.finishedReply == nil {
                        emptyTranscript(chat)
                    }
                    ForEach(TranscriptRow.rows(from: chat.messages)) { row in
                        MessageRow(
                            role: row.message.role, blocks: row.message.content,
                            isConnected: store.connectionState == .connected
                        ) { source in
                            guard let id = row.message.id else { throw GatewayError.invalidResponse }
                            return try await store.image(source, sessionKey: session.key, messageID: id)
                        }
                    }
                    if let completed = chat.finishedReply { replyRow(completed) }
                    if let run = chat.run { replyRow(run) }
                    Color.clear.frame(height: 1).id(tail)
                }
                .padding()
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await store.refreshChat(session.key) }
            .onScrollGeometryChange(for: Bool.self) {
                $0.contentSize.height - $0.visibleRect.maxY < 120
            } action: { _, nearTail in
                followTail = nearTail
            }
            .onChange(of: chat.messages.last?.id) { _, _ in scrollToTail(proxy) }
            .onChange(of: chat.run) { _, _ in scrollToTail(proxy) }
            .onChange(of: chat.finishedReply) { _, _ in scrollToTail(proxy) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer(chat) }
        .navigationTitle(session.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: session.key) { await store.open(session.key) }
        .onChange(of: session.key) { _, _ in draftGeneration += 1 }
        .onDisappear { store.close(session.key) }
        .onChange(of: selection) { _, selected in
            guard !selected.isEmpty, !importing else { return }
            Task { await importPhotos(selected) }
        }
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

    @ViewBuilder private func replyRow(_ reply: StreamingReply) -> some View {
        if let message = reply.finalMessage, !message.content.isEmpty {
            MessageRow(role: message.role, blocks: message.content)
        } else if !reply.text.isEmpty {
            MessageRow(role: "assistant", blocks: [.text(reply.text)])
        }
        if !reply.isTerminal {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(reply.phase.replacingOccurrences(of: "_", with: " ").capitalized)
                    .lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if reply.endState == .aborted {
            Text("Stopped").font(.caption).foregroundStyle(.secondary)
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
            HStack(alignment: .bottom, spacing: 8) {
                PhotosPicker(
                    selection: $selection, maxSelectionCount: max(1, maximumDraftImages - images.count),
                    matching: .images
                ) {
                    Image(systemName: "photo").frame(width: 26, height: 28)
                }
                .accessibilityLabel("Add Photos")
                .buttonStyle(.bordered)
                .disabled(importing || chat.sending || images.count >= maximumDraftImages)
                messageField(chat)
                actionButton(chat)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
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
        .background(.quaternary, in: .rect(cornerRadius: 18))
        .overlay(alignment: .topLeading) {
            if text.isEmpty {
                Text("Message")
                    .foregroundStyle(.secondary)
                    .padding([.leading, .top], 10)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .disabled(chat.sending)
    }

    @ViewBuilder private func composerNotice(_ chat: Chat) -> some View {
        if let error = sendError ?? chat.error ?? (chat.messages.isEmpty ? nil : chat.historyError) {
            Text(error).font(.footnote).foregroundStyle(.red).padding(.horizontal, 4)
        } else if store.connectionState != .connected {
            Text(store.connectionState.label).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
        }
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
            Button("Stop", systemImage: "stop.fill") { Task { await store.abort(session: session.key) } }
                .disabled(chat.stopping || store.connectionState != .connected)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderedProminent)
        } else {
            Button("Send", systemImage: "arrow.up") { Task { await send() } }
                .disabled(!canSend || chat.sending || importing || pendingPastes > 0)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderedProminent)
        }
    }

    private var canSend: Bool {
        store.connectionState == .connected
            && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty)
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

private struct TranscriptRow: Identifiable {
    enum RowIdentity: Hashable {
        case message(String)
        case position(Int)
    }

    let id: RowIdentity
    let message: ChatMessage

    static func rows(from messages: [ChatMessage]) -> [Self] {
        var seenIDs: Set<String> = []
        return messages.enumerated().map { index, message in
            let stable = message.id.flatMap { seenIDs.insert($0).inserted ? RowIdentity.message($0) : nil }
            return Self(id: stable ?? .position(index), message: message)
        }
    }
}

private struct MessageRow: View {
    let role: String
    let blocks: [ChatBlock]
    var isConnected = true
    var loadImage: ((String) async throws -> Data)?

    var body: some View {
        let isUser = role == "user"
        VStack(alignment: .leading, spacing: 7) {
            Text(isUser ? "You" : role == "assistant" ? "Assistant" : "Tool")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let text):
                    Text(text).textSelection(.enabled)
                case .thinking(let text):
                    Text(text).font(.callout.italic()).foregroundStyle(.secondary).textSelection(.enabled)
                case .tool(let name):
                    Label(name, systemImage: "wrench").font(.callout).foregroundStyle(.secondary)
                case .image(let bytes):
                    Thumbnail(data: bytes, pixels: 512)
                        .scaledToFit()
                        .frame(maxWidth: 250, maxHeight: 220)
                        .clipShape(.rect(cornerRadius: 10))
                case .remoteImage(let source):
                    HistoricalImage(source: source, isConnected: isConnected, fetch: loadImage)
                case .unavailableImage:
                    Label("Image attachment", systemImage: "photo").foregroundStyle(.secondary)
                case .unknown:
                    EmptyView()
                }
            }
        }
        .padding(12)
        .background(
            isUser ? AnyShapeStyle(.tint.opacity(0.10)) : AnyShapeStyle(.quaternary), in: .rect(cornerRadius: 16)
        )
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }
}

private struct HistoricalImage: View {
    private struct LoadKey: Equatable { let source: String, isConnected: Bool, attempt: Int }

    let source: String
    let isConnected: Bool
    let fetch: ((String) async throws -> Data)?
    @State private var bytes: Data?
    @State private var loadedSource: String?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            if let bytes {
                Thumbnail(data: bytes, pixels: 512)
                    .scaledToFit()
                    .frame(maxWidth: 250, maxHeight: 220)
                    .clipShape(.rect(cornerRadius: 10))
            } else if failed, isConnected, fetch != nil {
                Button("Retry image", systemImage: "arrow.clockwise") { attempt += 1 }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            } else {
                Label("Image attachment", systemImage: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: LoadKey(source: source, isConnected: isConnected, attempt: attempt)) {
            if loadedSource != source {
                (bytes, loadedSource, failed) = (nil, nil, false)
            }
            guard bytes == nil, isConnected, let fetch else { return }
            failed = false
            do {
                bytes = try await fetch(source)
                loadedSource = source
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private struct Thumbnail: View {
    let data: Data
    let pixels: Int
    @State private var preview: CGImage?

    var body: some View {
        Group {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().accessibilityLabel("Attached image")
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: data) { preview = ImageAttachments.thumbnail(data, pixels: pixels) }
    }
}
