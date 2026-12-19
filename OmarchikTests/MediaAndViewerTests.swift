import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
struct MediaAndViewerTests {
    @Test func mediaURLVariantsPreservePercentEncodedPathAndQueryParameters() throws {
        let endpoint = try GatewayEndpoint("wss://example.com/team%2Fblue/")
        let thumb = try GatewayMedia.imageURL(
            source: "media://inbound/img.jpg", sessionKey: "s1", messageID: "m1",
            endpoint: endpoint, variant: .thumbnail
        )
        #expect(thumb.absoluteString.hasPrefix("https://example.com/team%2Fblue/__openclaw__/assistant-media?"))
        let thumbQuery = URLComponents(url: thumb, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(thumbQuery.contains(URLQueryItem(name: "variant", value: "thumbnail")))
        #expect(thumbQuery.contains(URLQueryItem(name: "width", value: "512")))

        let original = try GatewayMedia.imageURL(
            source: "media://inbound/img.jpg", sessionKey: "s1", messageID: "m1",
            endpoint: endpoint, variant: .original
        )
        #expect(original.absoluteString.hasPrefix("https://example.com/team%2Fblue/__openclaw__/assistant-media?"))
        let origQuery = URLComponents(url: original, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(!origQuery.contains { $0.name == "variant" })
        #expect(!origQuery.contains { $0.name == "width" })

        #expect(GatewayImageVariant.thumbnail.byteLimit == 8 * 1_024 * 1_024)
        #expect(GatewayImageVariant.original.byteLimit == 32 * 1_024 * 1_024)
    }

    @MainActor
    @Test func zoomableScrollViewConfiguresZoomBoundsAndResetsOnViewportChange() {
        let scroll = ChatImageScrollView()
        #expect(scroll.minimumZoomScale == 1)
        #expect(scroll.maximumZoomScale == 5)
        #expect(!scroll.panGestureRecognizer.isEnabled)
        #expect(scroll.viewForZooming(in: scroll) != nil)

        scroll.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
        scroll.layoutSubviews()
        #expect(scroll.contentSize == CGSize(width: 320, height: 640))
        scroll.zoomScale = 3
        scroll.scrollViewDidZoom(scroll)
        #expect(scroll.panGestureRecognizer.isEnabled)
        scroll.frame = CGRect(x: 0, y: 0, width: 640, height: 320)
        scroll.layoutSubviews()
        #expect(scroll.zoomScale == 1)
        #expect(scroll.contentSize == CGSize(width: 640, height: 320))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func storeServesCachedThumbnailOfflineAndSkipsIncognito() async throws {
        try await StoreHarness.withConnected { harness in
            let context = try #require(harness.store.cacheContext)
            let bytes = Data([0xFF, 0xD8, 0xFF, 0xD9])
            await harness.cache.storeThumbnail(
                bytes, source: "media://inbound/a.jpg", sessionKey: "s1", messageID: "m1", in: context
            )

            await harness.cache.storeThumbnail(
                bytes, source: "media://inbound/a.jpg", sessionKey: "s-incog", messageID: "m1", in: context
            )

            // Disconnect and wait until store observes offline before testing offline cache vs network.
            harness.currentSocket.close()
            try await harness.waitUntil { harness.store.connectionState != .connected }

            let loaded = try await harness.store.image(
                "media://inbound/a.jpg", sessionKey: "s1", messageID: "m1", variant: .thumbnail
            )
            #expect(loaded == bytes)

            // Incognito-flagged normal key must NOT return cached thumbnail offline.
            await harness.store.recordIncognitoFlags([ChatSession(key: "s-incog", incognito: true)])
            await #expect(throws: GatewayError.disconnected) {
                _ = try await harness.store.image(
                    "media://inbound/a.jpg", sessionKey: "s-incog", messageID: "m1", variant: .thumbnail
                )
            }

            // Original variant offline fails cleanly (triggers "Showing preview" fallback in viewer).
            await #expect(throws: GatewayError.disconnected) {
                _ = try await harness.store.image(
                    "media://inbound/a.jpg", sessionKey: "s1", messageID: "m1", variant: .original
                )
            }
        }
    }
}
