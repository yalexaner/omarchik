import CoreGraphics
import Foundation
import Observation

enum GalleryDismissGestureMath {
    static let dismissDistanceThreshold: CGFloat = 110
    static let dismissVelocityThreshold: CGFloat = 700

    static func shouldLockVerticalDismiss(translation: CGSize) -> Bool {
        abs(translation.height) > 8 && abs(translation.height) > abs(translation.width) * 1.2
    }

    static func shouldDismiss(translationY: CGFloat, velocityY: CGFloat) -> Bool {
        abs(translationY) > dismissDistanceThreshold || abs(velocityY) > dismissVelocityThreshold
    }

    static func backgroundOpacity(for offsetY: CGFloat) -> Double {
        max(0.2, 1.0 - Double(abs(offsetY)) / 420.0)
    }

    static func scale(for offsetY: CGFloat) -> CGFloat {
        max(0.92, 1.0 - abs(offsetY) / 3_000.0)
    }
}

@MainActor
@Observable
final class ChatGalleryPage {
    enum Status: Equatable { case loading, ready, previewOnly, unavailable }

    nonisolated static let previewPixels = 512
    nonisolated static let fullResolutionPixels = 3_072

    private(set) var index: Int?
    private(set) var displayed: CGImage?
    private(set) var status = Status.unavailable
    private(set) var hasFullResolution = false
    @ObservationIgnored private var previewImage: CGImage?
    @ObservationIgnored private var currentLoad = UUID()

    func isUnavailable(at index: Int) -> Bool { self.index == index && status == .unavailable }

    func seedPreview(_ image: CGImage?, for index: Int, canOpen: Bool) {
        self.index = index
        previewImage = image
        displayed = image
        hasFullResolution = false
        status = canOpen ? (image == nil ? .loading : .previewOnly) : .unavailable
    }

    func demoteToPreview(retainPreview: Bool, canOpen: Bool) {
        currentLoad = UUID()
        hasFullResolution = false
        if !canOpen {
            previewImage = nil
            displayed = nil
            status = .unavailable
            return
        }
        if retainPreview {
            displayed = previewImage
            status = previewImage == nil ? .loading : .previewOnly
        } else {
            previewImage = nil
            displayed = nil
            status = .loading
        }
    }

    func loadPreview(index: Int, in gallery: PresentedChatImage) async {
        guard let attachment = gallery.images.first(where: { $0.id == index }), attachment.canOpen else {
            self.index = index
            previewImage = nil
            displayed = nil
            hasFullResolution = false
            status = .unavailable
            return
        }
        if self.index == index, previewImage != nil { return }
        let load = UUID()
        currentLoad = load
        self.index = index
        if let seeded = gallery.initialPreview(for: attachment) {
            previewImage = seeded
            if displayed == nil { displayed = seeded }
            if !hasFullResolution { status = .previewOnly }
            return
        }
        let data = await fetchPreviewData(for: attachment, in: gallery)
        guard isCurrent(load), let data else { return }
        let decoded = await ChatThumbnailCache.shared.image(data, pixels: Self.previewPixels)
        guard isCurrent(load) else { return }
        previewImage = decoded
        if !hasFullResolution {
            displayed = decoded
            status = decoded == nil ? .loading : .previewOnly
        }
    }

    func load(index: Int, in gallery: PresentedChatImage) async {
        if self.index == index, hasFullResolution, status == .ready, displayed != nil { return }
        let load = UUID()
        currentLoad = load
        let switchingIndex = self.index != index
        self.index = index
        if switchingIndex {
            previewImage = nil
            displayed = nil
            hasFullResolution = false
        }
        guard let attachment = gallery.images.first(where: { $0.id == index }), attachment.canOpen else {
            previewImage = nil
            displayed = nil
            hasFullResolution = false
            status = .unavailable
            return
        }
        if displayed == nil, let seeded = gallery.initialPreview(for: attachment) {
            previewImage = seeded
            displayed = seeded
        }
        status = .loading
        if canReusePrefetchedPreview(for: attachment, in: gallery) {
            if displayed == nil { displayed = previewImage }
            await loadFullResolution(for: attachment, previewData: nil, gallery: gallery, load: load)
            return
        }
        let previewData = await fetchPreviewData(for: attachment, in: gallery)
        guard isCurrent(load) else { return }
        let decodedPreview = await decodePreviewIfNeeded(previewData, attachment: attachment)
        guard isCurrent(load) else { return }
        if let decodedPreview {
            previewImage = decodedPreview
            if !hasFullResolution { displayed = decodedPreview }
        }
        await loadFullResolution(for: attachment, previewData: previewData, gallery: gallery, load: load)
    }

    private func fetchPreviewData(for attachment: ChatImageAttachment, in gallery: PresentedChatImage) async -> Data? {
        if let available = gallery.preview(for: attachment) { return available }
        return try? await attachment.remoteData(.thumbnail, using: gallery.fetch)
    }

    private func canReusePrefetchedPreview(
        for attachment: ChatImageAttachment, in gallery: PresentedChatImage
    ) -> Bool {
        guard case .remote = attachment.content else { return false }
        return gallery.fetch != nil && previewImage != nil
    }

    private func decodePreviewIfNeeded(_ data: Data?, attachment: ChatImageAttachment) async -> CGImage? {
        if let previewImage { return previewImage }
        guard let data else { return nil }
        let pixels = attachment.embedded != nil ? Self.previewPixels : Self.fullResolutionPixels
        if case .remote = attachment.content {
            return await ChatThumbnailCache.shared.image(data, pixels: Self.previewPixels)
        }
        return await ChatThumbnailCache.shared.image(data, pixels: pixels)
    }

    private func loadFullResolution(
        for attachment: ChatImageAttachment, previewData: Data?, gallery: PresentedChatImage, load: UUID
    ) async {
        if case .remote = attachment.content, gallery.fetch != nil {
            let original = try? await attachment.remoteData(.original, using: gallery.fetch)
            guard isCurrent(load) else { return }
            let decodedOriginal = await decodeFull(original)
            guard isCurrent(load) else { return }
            if let decodedOriginal {
                displayed = decodedOriginal
                hasFullResolution = true
                status = .ready
            } else {
                hasFullResolution = false
                status = displayed == nil ? .unavailable : .previewOnly
            }
        } else {
            let decodedFull = await decodeFull(previewData)
            guard isCurrent(load) else { return }
            if let decodedFull {
                displayed = decodedFull
                hasFullResolution = true
                status = .ready
            } else {
                displayed = nil
                previewImage = nil
                hasFullResolution = false
                status = .unavailable
            }
        }
    }

    private func isCurrent(_ load: UUID) -> Bool { currentLoad == load && !Task.isCancelled }

    private func decodeFull(_ data: Data?) async -> CGImage? {
        guard let data else { return nil }
        return await ChatThumbnailCache.shared.image(data, pixels: Self.fullResolutionPixels)
    }
}

@MainActor
@Observable
final class ChatGalleryController {
    let gallery: PresentedChatImage
    private(set) var pages: [Int: ChatGalleryPage]
    @ObservationIgnored private var activationToken = UUID()

    init(gallery: PresentedChatImage) {
        self.gallery = gallery
        let initialPosition = gallery.images.firstIndex { $0.id == gallery.initialSelection } ?? 0
        var created: [Int: ChatGalleryPage] = [:]
        for (position, attachment) in gallery.images.enumerated() {
            let page = ChatGalleryPage()
            if abs(position - initialPosition) <= 1 {
                page.seedPreview(
                    gallery.initialPreview(for: attachment), for: attachment.id, canOpen: attachment.canOpen
                )
            } else if !attachment.canOpen {
                page.seedPreview(nil, for: attachment.id, canOpen: false)
            }
            created[attachment.id] = page
        }
        pages = created
    }

    func page(for attachmentID: Int) -> ChatGalleryPage {
        if let existing = pages[attachmentID] { return existing }
        let created = ChatGalleryPage()
        pages[attachmentID] = created
        return created
    }

    func activate(selection: Int) async {
        let token = UUID()
        activationToken = token
        let activePosition = gallery.images.firstIndex { $0.id == selection }
        var neighborIDs: [Int] = []
        for (position, attachment) in gallery.images.enumerated() {
            let page = page(for: attachment.id)
            guard attachment.id != selection else { continue }
            let distance = activePosition.map { abs(position - $0) } ?? Int.max
            let keepPreview = distance <= 1
            page.demoteToPreview(retainPreview: keepPreview, canOpen: attachment.canOpen)
            if keepPreview, attachment.canOpen { neighborIDs.append(attachment.id) }
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.loadActivePage(selection: selection, token: token)
            }
            for neighborID in neighborIDs {
                group.addTask {
                    await self.loadNeighborPreview(attachmentID: neighborID, token: token)
                }
            }
        }
    }

    private func loadActivePage(selection: Int, token: UUID) async {
        guard activationToken == token, !Task.isCancelled else { return }
        await page(for: selection).load(index: selection, in: gallery)
    }

    private func loadNeighborPreview(attachmentID: Int, token: UUID) async {
        guard activationToken == token, !Task.isCancelled else { return }
        await page(for: attachmentID).loadPreview(index: attachmentID, in: gallery)
    }
}
