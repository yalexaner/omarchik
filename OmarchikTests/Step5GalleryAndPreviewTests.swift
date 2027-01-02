import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct Step5GalleryAndPreviewTests {
    private func png(width: Int, height: Int? = nil) -> Data {
        let size = CGSize(width: width, height: height ?? width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    @Test func galleryControllerBoundsFullResToActivePageAndDropsDistantPages() async throws {
        let attachments = (0..<5).map { idx in
            ChatImageAttachment(id: idx, content: .remote(source: "media://inbound/\(idx).png", messageID: "m\(idx)"))
        }
        let previews = Dictionary(uniqueKeysWithValues: (0..<5).map { ($0, png(width: 16)) })
        let gallery = PresentedChatImage(images: attachments, initialIndex: 0, previews: previews) { _, id, variant in
            #expect(variant == .original)
            let number = Int(id.dropFirst()) ?? 0
            return self.png(width: 40 + number * 4)
        }
        let controller = ChatGalleryController(gallery: gallery)
        for selection in 0..<5 {
            await controller.activate(selection: selection)
        }

        // At selection 4: only page 4 holds full-res; page 3 holds preview only; pages 0..2 are demoted to nil.
        #expect(controller.page(for: 4).hasFullResolution && controller.page(for: 4).displayed?.width == 56)
        #expect(!controller.page(for: 3).hasFullResolution && controller.page(for: 3).displayed?.width == 16)
        for distant in 0...2 {
            #expect(!controller.page(for: distant).hasFullResolution)
            #expect(controller.page(for: distant).displayed == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func swipingAwayDuringOriginalFetchInvalidatesLoadToken() async throws {
        let attachments = (0..<3).map { idx in
            ChatImageAttachment(id: idx, content: .remote(source: "media://inbound/\(idx).png", messageID: "m\(idx)"))
        }
        let previews = Dictionary(uniqueKeysWithValues: (0..<3).map { ($0, png(width: 12)) })
        let gate = LatchedGate()
        var startedZero = false
        let gallery = PresentedChatImage(images: attachments, initialIndex: 0, previews: previews) { _, id, _ in
            if id == "m0" {
                startedZero = true
                try await gate.wait()
                return self.png(width: 64)
            }
            return self.png(width: 48)
        }
        let controller = ChatGalleryController(gallery: gallery)
        let firstTask = Task { await controller.activate(selection: 0) }
        defer {
            gate.release()
            firstTask.cancel()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !startedZero {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Swipe to page 2 while page 0's original fetch is suspended: page 0 is demoted & invalidated.
        await controller.activate(selection: 2)
        gate.release()
        await firstTask.value

        #expect(controller.page(for: 2).hasFullResolution && controller.page(for: 2).displayed?.width == 48)
        #expect(!controller.page(for: 0).hasFullResolution && controller.page(for: 0).displayed == nil)
    }

    @Test(.timeLimit(.minutes(1))) func neighborPreviewLoadsWhileActiveOriginalFetchIsSuspended() async throws {
        let attachments = (0..<3).map { idx in
            ChatImageAttachment(id: idx, content: .remote(source: "media://inbound/\(idx).png", messageID: "m\(idx)"))
        }
        let gate = LatchedGate()
        var startedActiveOriginal = false
        let gallery = PresentedChatImage(
            images: attachments, initialIndex: 0, previews: [0: png(width: 12)]
        ) { _, id, variant in
            if id == "m0", variant == .original {
                startedActiveOriginal = true
                try await gate.wait()
                return self.png(width: 64)
            }
            #expect(id == "m1" && variant == .thumbnail)
            return self.png(width: 24)
        }
        let controller = ChatGalleryController(gallery: gallery)
        let activateTask = Task { await controller.activate(selection: 0) }
        defer {
            gate.release()
            activateTask.cancel()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !startedActiveOriginal || controller.page(for: 1).displayed == nil {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Adjacent page 1 preview is ready while active page 0's .original fetch is still suspended.
        #expect(!controller.page(for: 0).hasFullResolution)
        #expect(controller.page(for: 1).displayed?.width == 24)
        #expect(!controller.page(for: 1).hasFullResolution && controller.page(for: 1).status == .previewOnly)
        #expect(controller.page(for: 2).displayed == nil)

        gate.release()
        await activateTask.value
        #expect(controller.page(for: 0).hasFullResolution && controller.page(for: 0).displayed?.width == 64)
        #expect(!controller.page(for: 1).hasFullResolution && controller.page(for: 1).displayed?.width == 24)
    }

    @Test func scrollViewAspectFitsDoubleTapZoomsAndResetsOffPage() async throws {
        let wideBytes = png(width: 400, height: 200)
        let decoded = try #require(await ChatThumbnailCache.shared.imageWithDigest(wideBytes, pixels: 512))
        let syncHit = ChatThumbnailCache.shared.cachedImage(digest: decoded.digest, pixels: 512)
        #expect(syncHit?.width == 400 && syncHit?.height == 200)

        let scroll = ChatImageScrollView()
        var zoomEvents: [Bool] = []
        scroll.onZoomChanged = { zoomEvents.append($0) }
        scroll.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
        scroll.show(decoded.image)
        scroll.layoutSubviews()

        // 2:1 image in 320x640 viewport fits to 320x160 centered vertically at y = 240.
        #expect(abs(scroll.displayedImageFrame.width - 320) <= 0.5)
        #expect(abs(scroll.displayedImageFrame.height - 160) <= 0.5)
        #expect(abs(scroll.displayedImageFrame.minY - 240) <= 0.5)

        scroll.toggleDoubleTapZoom(at: CGPoint(x: 160, y: 80), animated: false)
        #expect(scroll.zoomScale > 2.0 && scroll.panGestureRecognizer.isEnabled)
        #expect(zoomEvents.last == true)

        scroll.resetZoomIfNeeded()
        #expect(scroll.zoomScale == 1 && !scroll.panGestureRecognizer.isEnabled)
        #expect(zoomEvents.last == false)

        // Dismiss gesture math separates horizontal paging from vertical dismiss.
        #expect(!GalleryDismissGestureMath.shouldLockVerticalDismiss(translation: CGSize(width: 40, height: 12)))
        #expect(GalleryDismissGestureMath.shouldLockVerticalDismiss(translation: CGSize(width: 10, height: 30)))
        #expect(!GalleryDismissGestureMath.shouldDismiss(translationY: 60, velocityY: 200))
        #expect(GalleryDismissGestureMath.shouldDismiss(translationY: 120, velocityY: 100))
        #expect(GalleryDismissGestureMath.shouldDismiss(translationY: 40, velocityY: 800))
    }

    @Test func modelFallbackPreviewTextAndStructuredMetadataFilterAccurateCases() {
        #expect(
            ChatPreviewResolver.isModelFallbackPreviewText(
                "Model switched from google/gemini-4-neon to openai/gpt-6.3-astra (auth)."
            ))
        #expect(ChatPreviewResolver.isModelFallbackPreviewText("Model switched from A to B."))
        #expect(
            ChatPreviewResolver.isModelFallbackPreviewText(
                "Selected model google/gemini-4-neon restored (was openai/gpt-6.3-astra)."
            ))
        #expect(ChatPreviewResolver.isModelFallbackPreviewText("↪️ Model Fallback: gpt (selected gemini; auth)"))
        #expect(ChatPreviewResolver.isModelFallbackPreviewText("↪️ Model Fallback cleared: gemini"))
        // Normal prose mentioning model switch is never stripped.
        #expect(!ChatPreviewResolver.isModelFallbackPreviewText("I noticed the model switched from A to B earlier."))
        #expect(!ChatPreviewResolver.isModelFallbackPreviewText("Model switched."))

        let fallback = ChatMessage(
            role: "assistant", content: [.text("Switched")], stopReason: "stop",
            deliveryMirror: DeliveryMirror(kind: "model-fallback")
        )
        let plugin = ChatMessage(
            role: "assistant", content: [.text("Plugin")], stopReason: "stop",
            deliveryMirror: DeliveryMirror(kind: "plugin-notice")
        )
        #expect(fallback.isModelFallbackNotice && !plugin.isModelFallbackNotice)
    }

    @Test func previewResolverHandlesLoadedCollisionDerivedAdvancementAndMissingTimestamps() {
        // 1. Newer exact-text cross-device collision against an older loaded notice preserves newer server preview.
        let olderNotice = ChatMessage(
            role: "assistant", id: "n1", content: [.text("Retry scheduled")], recordTimestampMs: 1_000,
            stopReason: "stop", deliveryMirror: DeliveryMirror(kind: "plugin-notice")
        )
        let olderReply = ChatMessage(
            role: "assistant", id: "a1", content: [.text("Old answer")], recordTimestampMs: 900, stopReason: "stop"
        )
        let loadedSummary = ChatPreviewResolver.summary(for: [olderReply, olderNotice])
        let newerCrossDevice = ChatSession(
            key: "s1", lastMessagePreview: "Retry scheduled", lastInteractionAt: 2_000
        )
        let collisionResult = ChatPreviewResolver.resolveIncomingSession(
            newerCrossDevice,
            context: .init(
                previousSession: nil, previousProvenance: nil, loadedSummary: loadedSummary, cachedSummary: nil
            )
        )
        #expect(collisionResult.session.lastMessagePreview == "Retry scheduled")
        #expect(collisionResult.provenance == .server(rawPreview: "Retry scheduled", effectiveTs: 2_000))

        // 2. Same timestamp notice match substitutes "Old answer" and records .derivedFromHistory.
        let sameEpochNotice = ChatSession(
            key: "s1", lastMessagePreview: "Retry scheduled", lastInteractionAt: 1_000
        )
        let substituted = ChatPreviewResolver.resolveIncomingSession(
            sameEpochNotice,
            context: .init(
                previousSession: nil, previousProvenance: nil, loadedSummary: loadedSummary, cachedSummary: nil
            )
        )
        #expect(substituted.session.lastMessagePreview == "Old answer")

        // 3. Locally substituted preview advances on new untimestamped history, whereas .server stays preserved.
        let untimestampedNext = ChatPreviewResolver.summary(for: [
            ChatMessage(role: "assistant", id: "a2", content: [.text("Turn 2 reply")], stopReason: "stop")
        ])
        let advancedDerived = ChatPreviewResolver.resolveHistoryUpdate(
            session: substituted.session, currentProvenance: substituted.provenance, summary: untimestampedNext
        )
        #expect(advancedDerived?.session.lastMessagePreview == "Turn 2 reply")

        let untimestampedServer = ChatSession(key: "s1", lastMessagePreview: "Server text")
        let keptServer = ChatPreviewResolver.resolveHistoryUpdate(
            session: untimestampedServer,
            currentProvenance: .server(rawPreview: "Server text", effectiveTs: nil),
            summary: untimestampedNext
        )
        #expect(keptServer == nil)
    }

    @Test func previewResolverPreservesExactTemplateCollisionInIncomingAndHistoryPaths() {
        let template = "Model switched from google/gemini-4-neon to openai/gpt-6.3-astra (auth)."
        let oldReply = ChatMessage(
            role: "assistant", id: "r1", content: [.text("Old answer")], recordTimestampMs: 900, stopReason: "stop"
        )
        let oldNotice = ChatMessage(
            role: "assistant", id: "n1", content: [.text(template)], recordTimestampMs: 1_000,
            stopReason: "stop", deliveryMirror: DeliveryMirror(kind: "model-fallback")
        )
        let summaryWithNotice = ChatPreviewResolver.summary(for: [oldReply, oldNotice])
        let newerSameTemplate = ChatSession(key: "s1", lastMessagePreview: template, lastInteractionAt: 2_000)

        let loadedCollision = ChatPreviewResolver.resolveIncomingSession(
            newerSameTemplate,
            context: .init(
                previousSession: nil, previousProvenance: nil, loadedSummary: summaryWithNotice, cachedSummary: nil
            )
        )
        #expect(loadedCollision.session.lastMessagePreview == template)
        #expect(loadedCollision.provenance == .server(rawPreview: template, effectiveTs: 2_000))

        let cachedCollision = ChatPreviewResolver.resolveIncomingSession(
            newerSameTemplate,
            context: .init(
                previousSession: nil, previousProvenance: nil, loadedSummary: nil, cachedSummary: summaryWithNotice
            )
        )
        #expect(cachedCollision.session.lastMessagePreview == template)
        #expect(cachedCollision.provenance == .server(rawPreview: template, effectiveTs: 2_000))

        let historyCollision = ChatPreviewResolver.resolveHistoryUpdate(
            session: newerSameTemplate, currentProvenance: loadedCollision.provenance, summary: summaryWithNotice
        )
        #expect(historyCollision == nil)
    }

    @Test func previewResolverUsesLaggedCachedFallbackAndPreservesNewerRealPreview() {
        let template = "Model switched from google/gemini-4-neon to openai/gpt-6.3-astra (auth)."
        let laggedCache = ChatPreviewResolver.summary(for: [
            ChatMessage(
                role: "assistant", id: "c1", content: [.text("Cached real reply")],
                recordTimestampMs: 2_000, stopReason: "stop"
            )
        ])
        let laggedFallback = ChatSession(key: "s2", lastMessagePreview: template, lastInteractionAt: 3_000)
        let laggedResult = ChatPreviewResolver.resolveIncomingSession(
            laggedFallback,
            context: .init(
                previousSession: nil, previousProvenance: nil, loadedSummary: nil, cachedSummary: laggedCache
            )
        )
        #expect(laggedResult.session.lastMessagePreview == "Cached real reply")

        let newerReal = ChatSession(key: "s2", lastMessagePreview: "Fresh cross-device reply", lastInteractionAt: 4_000)
        let realResult = ChatPreviewResolver.resolveIncomingSession(
            newerReal,
            context: .init(
                previousSession: laggedResult.session, previousProvenance: laggedResult.provenance,
                loadedSummary: nil, cachedSummary: nil
            )
        )
        #expect(realResult.session.lastMessagePreview == "Fresh cross-device reply")
        #expect(realResult.provenance == .server(rawPreview: "Fresh cross-device reply", effectiveTs: 4_000))
    }

    private func seedFallbackSessions(in harness: StoreHarness, fallbackText: String) async throws {
        let context = try #require(harness.store.cacheContext)
        await harness.cache.storeTranscript(
            CachedTranscript(
                messages: [
                    ChatMessage(role: "user", id: "cu1", content: [.text("Hi")], timestamp: 1_000),
                    ChatMessage(
                        role: "assistant", id: "ca1", content: [.text("Cached real reply")],
                        recordTimestampMs: 2_000, stopReason: "stop"
                    ),
                    ChatMessage(
                        role: "assistant", id: "cn1", content: [.text(fallbackText)],
                        recordTimestampMs: 2_100, stopReason: "stop",
                        deliveryMirror: DeliveryMirror(kind: "model-fallback")
                    )
                ],
                deltaCursor: nil, olderPage: nil
            ),
            for: "s-cached", in: context
        )
        await harness.cache.storeTranscript(
            CachedTranscript(
                messages: [
                    ChatMessage(role: "user", id: "lu1", content: [.text("Hi")], timestamp: 1_000),
                    ChatMessage(
                        role: "assistant", id: "la2", content: [.text("Cached lagged reply")],
                        recordTimestampMs: 2_000, stopReason: "stop"
                    )
                ],
                deltaCursor: nil, olderPage: nil
            ),
            for: "s-cached-lag", in: context
        )
        harness.store.chats["s-loaded"] = Chat(
            messages: [
                ChatMessage(role: "assistant", id: "la1", content: [.text("Loaded real reply")], stopReason: "stop"),
                ChatMessage(
                    role: "assistant", id: "ln1", content: [.text("Model switched.")], stopReason: "stop",
                    deliveryMirror: DeliveryMirror(kind: "model-fallback")
                )
            ],
            hasCompletedInitialLoad: true
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func storeFiltersFallbackAcrossLoadedCachedUnloadedAndOutOfOrderPaths() async throws {
        try await StoreHarness.withConnected { harness in
            let fallbackText = "Model switched from google/gemini-4-neon to openai/gpt-6.3-astra (auth)."
            try await seedFallbackSessions(in: harness, fallbackText: fallbackText)

            let listTask = Task { await harness.store.refreshSessions() }
            let listReq = try await harness.nextRequest(method: "sessions.list")
            harness.currentSocket.replyJSON(
                id: listReq.id,
                payload: """
                    {"sessions":[
                        {"key":"s-loaded","lastMessagePreview":"Model switched."},
                        {"key":"s-cached","lastMessagePreview":"\(fallbackText)","lastInteractionAt":2100},
                        {"key":"s-cached-lag","lastMessagePreview":"\(fallbackText)","lastInteractionAt":3000},
                        {"key":"s-cold","lastMessagePreview":"\(fallbackText)","lastInteractionAt":3000}
                    ]}
                    """
            )
            await listTask.value

            let byKey = Dictionary(uniqueKeysWithValues: harness.store.sessions.map { ($0.key, $0) })
            #expect(byKey["s-loaded"]?.lastMessagePreview == "Loaded real reply")
            #expect(byKey["s-cached"]?.lastMessagePreview == "Cached real reply")
            #expect(byKey["s-cached-lag"]?.lastMessagePreview == "Cached lagged reply")
            #expect(byKey["s-cold"]?.lastMessagePreview == nil)

            // Out-of-order: s-cold later receives history -> advances from sanitized nil to "Cold real reply".
            let histTask = Task { await harness.store.refreshHistory("s-cold") }
            let histReq = try await harness.nextRequest(method: "chat.history")
            let realRow =
                #"{"role":"assistant","id":"xa1","#
                + #""content":[{"type":"text","text":"Cold real reply"}],"stopReason":"stop"}"#
            let noticeRow =
                #"{"role":"assistant","id":"xn1","content":[{"type":"text","text":"\#(fallbackText)"}],"#
                + #""stopReason":"stop","openclawDeliveryMirror":{"kind":"model-fallback"}}"#
            harness.currentSocket.replyJSON(id: histReq.id, payload: #"{"messages":[\#(realRow),\#(noticeRow)]}"#)
            await histTask.value

            #expect(harness.store.sessions.first { $0.key == "s-cold" }?.lastMessagePreview == "Cold real reply")
            harness.store.resetChats()
            #expect(harness.store.previewProvenance.isEmpty)
        }
    }
}
