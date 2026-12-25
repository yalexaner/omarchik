import SwiftUI

typealias ChatImageFetch = @MainActor (String, String, GatewayImageVariant) async throws -> Data

struct ChatImageAttachment: Identifiable, Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case embedded(Data)
        case remote(source: String, messageID: String?)
        case unavailable
    }

    let id: Int
    let content: Content

    var canOpen: Bool {
        switch content {
        case .embedded, .remote(_, .some): true
        case .remote(_, nil), .unavailable: false
        }
    }

    var embedded: Data? {
        if case .embedded(let bytes) = content { return bytes }
        return nil
    }

    @MainActor
    func remoteData(_ variant: GatewayImageVariant, using fetch: ChatImageFetch?) async throws -> Data {
        guard case .remote(let source, let messageID?) = content, let fetch else {
            throw GatewayError.invalidResponse
        }
        return try await fetch(source, messageID, variant)
    }
}

struct ChatMessageParts {
    let otherBlocks: [ChatBlock]
    let images: [ChatImageAttachment]

    init(
        _ blocks: [ChatBlock], messageID: String?,
        resolveRemoteID: ((String) -> String?)? = nil
    ) {
        var images: [ChatImageAttachment] = []
        var others: [ChatBlock] = []
        for block in blocks {
            let content: ChatImageAttachment.Content
            switch block {
            case .image(let bytes): content = .embedded(bytes)
            case .remoteImage(let source):
                let resolved = if let resolveRemoteID { resolveRemoteID(source) } else { messageID }
                content = .remote(source: source, messageID: resolved)
            case .unavailableImage: content = .unavailable
            default:
                others.append(block)
                continue
            }
            images.append(.init(id: images.count, content: content))
        }
        self.images = images
        otherBlocks = others
    }
}

struct ChatImagePreviews {
    private var attachments: [Int: ChatImageAttachment] = [:]
    private var bytes: [Int: Data] = [:]

    init(_ images: [ChatImageAttachment] = []) { update(images) }

    var isEmpty: Bool { attachments.isEmpty && bytes.isEmpty }
    var storedAttachmentCount: Int { attachments.count }

    mutating func update(_ images: [ChatImageAttachment]) {
        let remoteOnly = images.filter {
            if case .remote = $0.content { return true }
            return false
        }
        let next = Dictionary(uniqueKeysWithValues: remoteOnly.map { ($0.id, $0) })
        bytes = bytes.filter { next[$0.key] == attachments[$0.key] }
        attachments = next
    }

    mutating func store(_ preview: Data, for attachment: ChatImageAttachment) {
        guard case .remote = attachment.content, attachments[attachment.id] == attachment else { return }
        bytes[attachment.id] = preview
    }

    func preview(for attachment: ChatImageAttachment) -> Data? {
        if let embedded = attachment.embedded { return embedded }
        guard attachments[attachment.id] == attachment else { return nil }
        return bytes[attachment.id]
    }
}

struct ChatImageStripView: View {
    let images: [ChatImageAttachment]
    let isConnected: Bool
    let loadImage: ChatImageFetch?
    let onOpenImage: ((PresentedChatImage) -> Void)?
    let stateKey: String?
    let uiState: ChatTranscriptUIState?
    @State private var localPreviews: ChatImagePreviews
    @State private var previewRevision = 0
    @State private var mountedKey: String?

    init(
        images: [ChatImageAttachment], isConnected: Bool, loadImage: ChatImageFetch?,
        onOpenImage: ((PresentedChatImage) -> Void)?,
        stateKey: String? = nil, uiState: ChatTranscriptUIState? = nil
    ) {
        self.images = images
        self.isConnected = isConnected
        self.loadImage = loadImage
        self.onOpenImage = onOpenImage
        self.stateKey = stateKey
        self.uiState = uiState
        let useHoisted = stateKey != nil && uiState != nil
        _localPreviews = State(initialValue: useHoisted ? ChatImagePreviews() : ChatImagePreviews(images))
    }

    private var activePreviews: ChatImagePreviews {
        _ = previewRevision
        if let stateKey, let uiState {
            return uiState.imagePreviews(for: stateKey, images: images)
        }
        return localPreviews
    }

    var body: some View {
        Group {
            if images.count > 1 {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 6) {
                        ForEach(images) { image in tile(image, inStrip: true) }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(maxWidth: images.count == 2 ? 214 : 310)
                .frame(height: 140)
            } else if let image = images.first {
                tile(image, inStrip: false)
            }
        }
        .onAppear { syncMountedKey(stateKey) }
        .onChange(of: stateKey) { _, next in syncMountedKey(next) }
        .onDisappear { releaseMountedKey() }
        .onChange(of: images, initial: true) { _, current in
            if let stateKey, let uiState {
                _ = uiState.imagePreviews(for: stateKey, images: current)
            } else {
                localPreviews.update(current)
            }
        }
    }

    private func syncMountedKey(_ next: String?) {
        guard mountedKey != next else { return }
        if let previous = mountedKey { uiState?.releaseImagePreviews(for: previous) }
        if let next, let uiState {
            uiState.retainImagePreviews(for: next)
            mountedKey = next
        } else {
            mountedKey = nil
        }
    }

    private func releaseMountedKey() {
        guard let previous = mountedKey else { return }
        uiState?.releaseImagePreviews(for: previous)
        mountedKey = nil
    }

    private func tile(_ image: ChatImageAttachment, inStrip: Bool) -> some View {
        let previews = activePreviews
        return ChatImageTile(
            attachment: image, preview: previews.preview(for: image), inStrip: inStrip,
            isConnected: isConnected, fetch: loadImage,
            onPreview: { data in
                if let stateKey, let uiState {
                    uiState.storeImagePreview(data, for: image, key: stateKey, images: images)
                    previewRevision += 1
                } else {
                    localPreviews.store(data, for: image)
                }
            },
            onOpen: {
                let current = activePreviews
                var ready: [Int: Data] = [:]
                for attachment in images {
                    ready[attachment.id] = current.preview(for: attachment)
                }
                onOpenImage?(
                    PresentedChatImage(images: images, initialIndex: image.id, previews: ready, fetch: loadImage)
                )
            }
        )
    }

}

struct ChatImageTile: View {
    struct LoadKey: Equatable {
        let attachment: ChatImageAttachment
        let isConnected: Bool
        let attempt: Int
    }

    struct Actions {
        let opensGallery: Bool
        let retriesThumbnail: Bool

        init(attachment: ChatImageAttachment, thumbnailFailed: Bool, isConnected: Bool) {
            opensGallery = attachment.canOpen
            retriesThumbnail = attachment.canOpen && thumbnailFailed && isConnected
        }
    }

    let attachment: ChatImageAttachment
    let preview: Data?
    let inStrip: Bool
    let isConnected: Bool
    let fetch: ChatImageFetch?
    let onPreview: (Data) -> Void
    let onOpen: () -> Void
    @State private var failed: ChatImageAttachment?
    @State private var attempt = 0

    var body: some View {
        let actions = Actions(
            attachment: attachment, thumbnailFailed: failed == attachment && preview == nil, isConnected: isConnected
        )
        ZStack(alignment: .bottomTrailing) {
            if actions.opensGallery {
                Button(action: onOpen) { thumbnail }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open image")
            } else {
                placeholder
            }
            if actions.retriesThumbnail {
                Button("Retry thumbnail", systemImage: "arrow.clockwise") { attempt += 1 }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(6)
            }
        }
        .task(id: LoadKey(attachment: attachment, isConnected: isConnected, attempt: attempt)) {
            guard preview == nil, case .remote(_, .some) = attachment.content, fetch != nil else { return }
            failed = nil
            do {
                let bytes = try await attachment.remoteData(.thumbnail, using: fetch)
                if !Task.isCancelled { onPreview(bytes) }
            } catch {
                if !Task.isCancelled { failed = attachment }
            }
        }
    }

    @ViewBuilder private var thumbnail: some View {
        if let preview {
            if inStrip {
                Thumbnail(data: preview, pixels: 512)
                    .scaledToFill()
                    .frame(width: 140, height: 140)
                    .clipShape(.rect(cornerRadius: 12))
            } else {
                Thumbnail(data: preview, pixels: 512)
                    .scaledToFit()
                    .frame(maxWidth: 250, maxHeight: 160)
                    .clipShape(.rect(cornerRadius: 12))
            }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        Image(systemName: "photo")
            .font(.title3)
            .foregroundStyle(.secondary)
            .frame(width: inStrip ? 140 : 132, height: inStrip ? 140 : 96)
            .background(.quaternary, in: .rect(cornerRadius: 12))
            .accessibilityLabel("Image attachment")
    }
}

struct Thumbnail: View {
    let data: Data
    let pixels: Int
    @State private var preview: CGImage?

    private struct Key: Equatable {
        let data: Data
        let pixels: Int
    }

    var body: some View {
        Group {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().accessibilityLabel("Attached image")
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: Key(data: data, pixels: pixels)) {
            preview = nil
            let image = await ChatThumbnailCache.shared.image(data, pixels: pixels)
            if !Task.isCancelled { preview = image }
        }
    }
}
