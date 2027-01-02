import CoreGraphics
import CryptoKit
import Foundation

private final class SynchronizedImageCache: @unchecked Sendable {
    private final class Entry {
        let image: CGImage

        init(_ image: CGImage) { self.image = image }
    }

    private let cache = NSCache<NSString, Entry>()

    init(totalCostLimit: Int, countLimit: Int) {
        cache.totalCostLimit = totalCostLimit
        cache.countLimit = countLimit
    }

    func image(forKey key: String) -> CGImage? {
        cache.object(forKey: key as NSString)?.image
    }

    func store(_ image: CGImage, forKey key: String) {
        cache.setObject(Entry(image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }
}

actor ChatThumbnailCache {
    static let shared = ChatThumbnailCache()

    private let storage = SynchronizedImageCache(totalCostLimit: 32 * 1_024 * 1_024, countLimit: 128)

    nonisolated static func cacheKey(digest: String, pixels: Int) -> String {
        "\(pixels):\(digest)"
    }

    nonisolated func cachedImage(digest: String, pixels: Int) -> CGImage? {
        storage.image(forKey: Self.cacheKey(digest: digest, pixels: pixels))
    }

    func image(_ bytes: Data, pixels: Int) -> CGImage? {
        imageWithDigest(bytes, pixels: pixels)?.image
    }

    func imageWithDigest(_ bytes: Data, pixels: Int) -> (image: CGImage, digest: String)? {
        guard !Task.isCancelled else { return nil }
        let digest = Data(SHA256.hash(data: bytes)).base64EncodedString()
        let key = Self.cacheKey(digest: digest, pixels: pixels)
        if let hit = storage.image(forKey: key) { return (hit, digest) }
        guard let decoded = ImageAttachments.thumbnail(bytes, pixels: pixels), !Task.isCancelled else { return nil }
        storage.store(decoded, forKey: key)
        return (decoded, digest)
    }
}
