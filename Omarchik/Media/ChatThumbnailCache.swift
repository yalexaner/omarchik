import CoreGraphics
import CryptoKit
import Foundation

actor ChatThumbnailCache {
    static let shared = ChatThumbnailCache()

    private final class Entry {
        let image: CGImage

        init(_ image: CGImage) { self.image = image }
    }

    private let cache = NSCache<NSString, Entry>()

    init() {
        cache.totalCostLimit = 32 * 1_024 * 1_024
        cache.countLimit = 128
    }

    func image(_ bytes: Data, pixels: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = "\(pixels):\(Data(SHA256.hash(data: bytes)).base64EncodedString())" as NSString
        if let entry = cache.object(forKey: key) { return entry.image }
        guard let decoded = ImageAttachments.thumbnail(bytes, pixels: pixels), !Task.isCancelled else { return nil }
        cache.setObject(Entry(decoded), forKey: key, cost: decoded.bytesPerRow * decoded.height)
        return decoded
    }
}
