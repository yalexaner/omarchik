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
    private struct DecodedPreview {
        let attachment: ChatImageAttachment
        let image: CGImage
        let digest: String
    }

    @State private var mountedKey: String?
    @State private var decodedByID: [Int: DecodedPreview] = [:]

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
            let currentByID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
            decodedByID = decodedByID.filter { currentByID[$0.key] == $0.value.attachment }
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
        let cached = decodedByID[image.id].flatMap { $0.attachment == image ? $0 : nil }
        return ChatImageTile(
            attachment: image, preview: previews.preview(for: image),
            initialImage: cached?.image, digest: cached?.digest, inStrip: inStrip,
            isConnected: isConnected, fetch: loadImage,
            onPreview: { data in
                if let stateKey, let uiState {
                    uiState.storeImagePreview(data, for: image, key: stateKey, images: images)
                    previewRevision += 1
                } else {
                    localPreviews.store(data, for: image)
                }
            },
            onDecoded: { cgImage, digest in
                decodedByID[image.id] = DecodedPreview(attachment: image, image: cgImage, digest: digest)
            },
            onOpen: {
                let current = activePreviews
                var ready: [Int: Data] = [:]
                var readyDecoded: [Int: CGImage] = [:]
                var readyDigests: [Int: String] = [:]
                for attachment in images {
                    ready[attachment.id] = current.preview(for: attachment)
                    if let entry = decodedByID[attachment.id], entry.attachment == attachment {
                        readyDecoded[attachment.id] = entry.image
                        readyDigests[attachment.id] = entry.digest
                    }
                }
                onOpenImage?(
                    PresentedChatImage(
                        images: images, initialIndex: image.id, previews: ready,
                        decodedPreviews: readyDecoded, previewDigests: readyDigests, fetch: loadImage
                    )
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
    var initialImage: CGImage?
    var digest: String?
    let inStrip: Bool
    let isConnected: Bool
    let fetch: ChatImageFetch?
    let onPreview: (Data) -> Void
    var onDecoded: ((CGImage, String) -> Void)?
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
                Thumbnail(data: preview, pixels: 512, initialImage: initialImage, digest: digest, onDecoded: onDecoded)
                    .scaledToFill()
                    .frame(width: 140, height: 140)
                    .clipShape(.rect(cornerRadius: 12))
            } else {
                Thumbnail(data: preview, pixels: 512, initialImage: initialImage, digest: digest, onDecoded: onDecoded)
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
    var initialImage: CGImage?
    var digest: String?
    var onDecoded: ((CGImage, String) -> Void)?
    @State private var preview: CGImage?
    @State private var loadedKey: Key?

    private struct Key: Equatable {
        let data: Data
        let pixels: Int
    }

    init(
        data: Data, pixels: Int, initialImage: CGImage? = nil, digest: String? = nil,
        onDecoded: ((CGImage, String) -> Void)? = nil
    ) {
        self.data = data
        self.pixels = pixels
        self.initialImage = initialImage
        self.digest = digest
        self.onDecoded = onDecoded
        let seeded =
            initialImage ?? digest.flatMap { ChatThumbnailCache.shared.cachedImage(digest: $0, pixels: pixels) }
        _preview = State(initialValue: seeded)
        _loadedKey = State(initialValue: seeded != nil ? Key(data: data, pixels: pixels) : nil)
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
            let key = Key(data: data, pixels: pixels)
            if loadedKey == key, preview != nil { return }
            let cached =
                initialImage ?? digest.flatMap { ChatThumbnailCache.shared.cachedImage(digest: $0, pixels: pixels) }
            if let cached {
                preview = cached
                loadedKey = key
                return
            }
            preview = nil
            let decoded = await ChatThumbnailCache.shared.imageWithDigest(data, pixels: pixels)
            if !Task.isCancelled {
                preview = decoded?.image
                loadedKey = decoded != nil ? key : nil
                if let decoded { onDecoded?(decoded.image, decoded.digest) }
            }
        }
    }
}
