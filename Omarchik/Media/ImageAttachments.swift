import Foundation
import ImageIO
import UniformTypeIdentifiers

struct DraftImage: Identifiable, Equatable, Sendable {
    let id = UUID()
    let data: Data
    let origin: ChatAttachment.Origin
}

enum ImageAttachmentError: LocalizedError {
    case unreadable, tooLarge

    var errorDescription: String? {
        switch self {
        case .unreadable: "This image couldn’t be opened."
        case .tooLarge: "These images are too large to send together. Try removing an attachment."
        }
    }
}

enum ImageAttachments {
    static func thumbnail(_ data: Data, pixels: Int) -> CGImage? {
        guard
            let source = CGImageSourceCreateWithData(
                data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
            )
        else { return nil }
        return thumbnail(source, pixels: pixels)
    }

    static func encode(
        _ draft: [DraftImage], message: String, policy: GatewayPolicy, diagnostics: any DiagnosticsSink
    ) throws -> [ChatAttachment] {
        guard !draft.isEmpty else { return [] }
        let budget = max(0, policy.maxPayload - 262_144 - message.utf8.count)
        guard budget > 0 else { throw ImageAttachmentError.tooLarge }
        let sources = try draft.map { image in
            guard
                let source = CGImageSourceCreateWithData(
                    image.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
                )
            else { throw ImageAttachmentError.unreadable }
            return source
        }

        for (pixels, quality) in [(2_048, 0.86), (1_600, 0.76), (1_200, 0.66), (900, 0.55), (640, 0.42), (480, 0.35)] {
            let batch = try sources.enumerated().map { index, source in
                try jpeg(source, pixels: pixels, quality: quality, index: index, origin: draft[index].origin)
            }
            if fits(batch, budget: budget, decodedLimit: policy.decodedImageLimit) {
                for image in batch {
                    diagnostics.record(
                        .media(image.origin, .encoded, width: image.width, height: image.height, bytes: image.sizeBytes)
                    )
                }
                return batch
            }
        }
        for image in draft {
            diagnostics.record(.media(image.origin, .rejected, width: 0, height: 0, bytes: image.data.count))
        }
        throw ImageAttachmentError.tooLarge
    }

    static func fits(_ batch: [ChatAttachment], budget: Int, decodedLimit: Int) -> Bool {
        batch.allSatisfy { $0.sizeBytes <= decodedLimit }
            && batch.reduce(0) { $0 + (($1.sizeBytes + 2) / 3) * 4 } <= budget
    }

    private static func thumbnail(_ source: CGImageSource, pixels: Int) -> CGImage? {
        let settings =
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels
            ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, settings as CFDictionary)
    }

    private static func jpeg(
        _ source: CGImageSource, pixels: Int, quality: Double, index: Int, origin: ChatAttachment.Origin
    ) throws -> ChatAttachment {
        guard let image = thumbnail(source, pixels: pixels) else { throw ImageAttachmentError.unreadable }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ImageAttachmentError.unreadable }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ImageAttachmentError.unreadable }
        return ChatAttachment(
            fileName: "image-\(index + 1).jpg", origin: origin, content: data as Data,
            sizeBytes: data.length, width: image.width, height: image.height
        )
    }
}
