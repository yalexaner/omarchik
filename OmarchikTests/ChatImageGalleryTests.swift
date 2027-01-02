import Foundation
import Testing
import UIKit

@testable import Omarchik

@Suite(.serialized)
@MainActor
struct ChatImageGalleryTests {
    @Test func groupsImageOnlyAndMixedContentForBothMessageRoles() throws {
        for role in ["user", "assistant"] {
            let message = ChatMessage(
                role: role, id: "m", content: [.text("First"), .image(Data([1])), .text("Second"), .unavailableImage]
            )
            let parts = ChatMessageParts(message.content, messageID: message.id)
            #expect(parts.otherBlocks == [.text("First"), .text("Second")])
            #expect(parts.images.map(\.content) == [.embedded(Data([1])), .unavailable])
            let imageOnly = ChatMessageParts([.remoteImage("media://inbound/only.png")], messageID: message.id)
            #expect(imageOnly.otherBlocks.isEmpty)
            #expect(imageOnly.images.map(\.content) == [.remote(source: "media://inbound/only.png", messageID: "m")])
        }
    }

    @Test func mixedGalleryUsesEachSourceIDIncludingAnExplicitMissingOverlayID() async throws {
        let history = ChatMessage(
            role: "assistant", id: "history", content: [.text("Answer"), .remoteImage("media://inbound/history.png")]
        )
        let overlay = ChatMessage(
            role: "assistant", id: "overlay", content: [.unavailableImage, .remoteImage("media://inbound/overlay.png")]
        )
        let merged = ChatTimelineBuilder.mergeOverlayFinal(overlay, into: history)
        let nilOverlay = ChatMessage(
            role: "assistant", content: [.remoteImage("media://inbound/missing.png")]
        )
        let withMissing = ChatTimelineBuilder.mergeOverlayFinal(nilOverlay, into: merged.message)
        let provenance = merged.remoteImageMessageIDs.merging(withMissing.remoteImageMessageIDs) { _, last in last }
        let turn = AssistantTurn(
            id: "turn", runId: nil, workSteps: [], finalMessage: withMissing.message,
            liveState: nil, summaryLabel: nil, finalRemoteImageMessageIDs: provenance
        )
        let parts = ChatMessageParts(
            withMissing.message.content, messageID: withMissing.message.id,
            resolveRemoteID: turn.messageID(forRemoteImage:)
        )
        let historyImage = try #require(parts.images.first)
        let overlayImage = try #require(parts.images.dropFirst(2).first)
        let missing = try #require(parts.images.last)
        #expect(parts.images.count == 4)
        #expect(parts.images.dropFirst().first?.content == .unavailable)
        #expect(!missing.canOpen)
        var calls: [MediaCall] = []
        let fetch: ChatImageFetch = { source, messageID, variant in
            calls.append(MediaCall(source: source, messageID: messageID, variant: variant))
            return png(width: 8)
        }
        let gallery = PresentedChatImage(
            images: parts.images, initialIndex: overlayImage.id, previews: [:], fetch: fetch)
        #expect(gallery.initialSelection == overlayImage.id)
        #expect(calls.isEmpty)

        _ = try await historyImage.remoteData(.thumbnail, using: fetch)
        let page = ChatGalleryPage()
        await page.load(index: gallery.initialSelection, in: gallery)
        #expect(page.status == .ready)
        #expect(
            calls == [
                MediaCall(source: "media://inbound/history.png", messageID: "history", variant: .thumbnail),
                MediaCall(source: "media://inbound/overlay.png", messageID: "overlay", variant: .thumbnail),
                MediaCall(source: "media://inbound/overlay.png", messageID: "overlay", variant: .original)
            ])
        await page.load(index: missing.id, in: gallery)
        #expect(page.status == .unavailable && page.displayed == nil)
        #expect(calls.count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func lateOriginalCannotReplaceNewPageAndFailureKeepsPreview() async throws {
        let first = ChatImageAttachment(
            id: 0, content: .remote(source: "media://inbound/first.png", messageID: "first"))
        let second = ChatImageAttachment(
            id: 1, content: .remote(source: "media://inbound/second.png", messageID: "second"))
        let gate = LatchedGate()
        var requestedFirst = false
        let gallery = PresentedChatImage(
            images: [first, second], initialIndex: 0, previews: [0: png(width: 8), 1: png(width: 12)]
        ) { _, messageID, variant in
            #expect(variant == .original)
            guard messageID == "first" else { throw GatewayError.disconnected }
            requestedFirst = true
            try await gate.wait()
            return png(width: 32)
        }
        let page = ChatGalleryPage()
        let oldLoad = Task { await page.load(index: 0, in: gallery) }
        defer {
            gate.release()
            oldLoad.cancel()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !requestedFirst {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(page.displayed?.width == 8)
        await page.load(index: 1, in: gallery)
        #expect(page.status == .previewOnly)
        #expect(page.displayed?.width == 12)
        gate.release()
        await oldLoad.value
        #expect(page.index == 1)
        #expect(page.displayed?.width == 12)
    }

    @Test func failedThumbnailLeavesOpenAndRetryAvailableAndOriginalLoads() async {
        let attachment = ChatImageAttachment(
            id: 0, content: .remote(source: "media://inbound/fixture.png", messageID: "m"))
        let actions = ChatImageTile.Actions(attachment: attachment, thumbnailFailed: true, isConnected: true)
        #expect(actions.opensGallery)
        #expect(actions.retriesThumbnail)
        let offline = ChatImageTile.Actions(attachment: attachment, thumbnailFailed: true, isConnected: false)
        #expect(offline.opensGallery && !offline.retriesThumbnail)

        var variants: [GatewayImageVariant] = []
        let gallery = PresentedChatImage(images: [attachment], initialIndex: 0, previews: [:]) { _, id, variant in
            #expect(id == "m")
            variants.append(variant)
            guard variant == .original else { throw GatewayError.disconnected }
            return png(width: 32)
        }
        let page = ChatGalleryPage()
        await page.load(index: gallery.initialSelection, in: gallery)
        #expect(variants == [.thumbnail, .original])
        #expect(page.status == .ready)
        #expect(page.displayed?.width == 32)
    }

    @Test func badEmbeddedPreviewEndsUnavailableForItsPage() async {
        let attachment = ChatImageAttachment(id: 0, content: .embedded(Data([1, 2, 3])))
        let gallery = PresentedChatImage(images: [attachment], initialIndex: 0, previews: [:], fetch: nil)
        let page = ChatGalleryPage()
        #expect(gallery.preview(for: attachment) != nil)
        #expect(!page.isUnavailable(at: 0))
        await page.load(index: 0, in: gallery)
        #expect(page.displayed == nil)
        #expect(page.isUnavailable(at: 0))
        #expect(!page.isUnavailable(at: 1))
    }

    @Test func previewUpdatesRetainMatchesAndRejectRemovedOrReplacedCompletions() {
        func remote(_ id: Int, _ source: String) -> ChatImageAttachment {
            .init(id: id, content: .remote(source: source, messageID: "m"))
        }
        let retained = remote(0, "retained")
        let old = remote(1, "old")
        let replacement = remote(1, "replacement")
        let removed = remote(2, "removed")
        var previews = ChatImagePreviews([retained, old, removed])
        previews.store(Data([1]), for: retained)
        previews.store(Data([2]), for: old)
        previews.store(Data([3]), for: removed)
        previews.update([retained, replacement])
        previews.store(Data([4]), for: old)
        previews.store(Data([5]), for: removed)
        #expect(previews.preview(for: retained) == Data([1]))
        #expect(previews.preview(for: replacement) == nil)
        previews.update([retained, old, removed])
        #expect(previews.preview(for: old) == nil)
        #expect(previews.preview(for: removed) == nil)
    }

    @Test func workStripFollowsToolBeforeFirstImageAndPrecedesNarration() throws {
        let pictures: [ChatBlock] = [.image(Data([1])), .unavailableImage]
        let work = ChatMessage(
            role: "assistant", id: "work",
            content: [
                .text("Before the strip"), .tool(kind: .call, callID: "tool", name: "draw", detail: nil),
                pictures[0], .text("After the strip"), pictures[1]
            ], runId: "run", stopReason: "toolUse"
        )
        let final = ChatMessage(role: "assistant", content: [.text("Done")], runId: "run", stopReason: "stop")
        let timeline = ChatTimelineBuilder.build(messages: [work, final])
        guard case .assistantTurn(let turn) = timeline.first else {
            Issue.record("Expected an assistant turn")
            return
        }
        let steps = turn.workSteps
        #expect(steps.count == 4)
        guard case .tool(_, .call, "tool", _, _) = steps.first,
            case .images(_, "work", let grouped) = steps.dropFirst().first,
            case .narration(_, "Before the strip") = steps.dropFirst(2).first,
            case .narration(_, "After the strip") = steps.last
        else {
            Issue.record("Expected the tool, grouped images, and narration in that order")
            return
        }
        #expect(grouped == pictures)
    }

    @Test(.timeLimit(.minutes(1)))
    func singleUserFourByThreeImageDecodesToFullPreviewWidth() async throws {
        let host = TranscriptTestHost.make()
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let photo = png(width: 400, height: 300)
        let chat = Chat(
            messages: [
                ChatMessage(role: "user", id: "u-embed", content: [.image(photo)]),
                ChatMessage(role: "user", id: "u-remote", content: [.remoteImage("media://inbound/photo.png")])
            ],
            hasCompletedInitialLoad: true
        )
        controller.apply(
            ChatTranscriptCollectionView(
                scopeKey: "c1::s1", chat: chat, isConnected: true, hasMeasuredComposerInset: true,
                composerInset: 60, pendingLocalSendIntent: nil, reduceMotion: true, uiState: state,
                loadImage: { _, _, _ in photo }, onOpenImage: { _ in }, onLoadEarlier: {},
                onRefresh: {}, onConsumeLocalSendIntent: { _ in }
            )
        )
        try await host.awaitFullySettled()
        for rowID in controller.lastItemIDs {
            try await TranscriptTestHost.waitUntil {
                listView.layoutIfNeeded()
                let height = (try? TranscriptTestHost.rowHeight(rowID: rowID, in: controller)) ?? 0
                return height >= 155 && controller.passiveFlush.pendingRows.isEmpty
                    && controller.passiveFlush.flushTask == nil
            }
            let path = try #require(controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: rowID)))
            let cell = try #require(listView.cellForItem(at: path) as? TranscriptUserCell)
            let imageView = try #require(cell.imageHostingController?.view)
            let height = try TranscriptTestHost.rowHeight(rowID: rowID, in: controller)
            #expect(height >= 155 && height <= 165)
            #expect(abs(imageView.bounds.width - cell.contentView.bounds.width) <= 0.5)
            #expect(imageView.bounds.height >= 155 && imageView.bounds.height <= 165)
        }
    }

    @Test func activatingPrefetchedRemoteNeighborSkipsDuplicateThumbnailAndKeepsPreviewFallback() async {
        let attachments = (0..<2).map { idx in
            ChatImageAttachment(id: idx, content: .remote(source: "media://inbound/\(idx).png", messageID: "m\(idx)"))
        }

        // 1. Successful promotion fetches page 1's .thumbnail once total (during prefetch) and .original once.
        var counts: [FetchKey: Int] = [:]
        let gallery = PresentedChatImage(
            images: attachments, initialIndex: 0, previews: [0: png(width: 12)]
        ) { _, id, variant in
            counts[FetchKey(messageID: id, variant: variant), default: 0] += 1
            return self.png(width: variant == .thumbnail ? 24 : 64)
        }
        let controller = ChatGalleryController(gallery: gallery)
        await controller.activate(selection: 0)
        #expect(counts[FetchKey(messageID: "m1", variant: .thumbnail)] == 1)
        #expect(controller.page(for: 1).displayed?.width == 24)

        await controller.activate(selection: 1)
        #expect(counts[FetchKey(messageID: "m1", variant: .thumbnail)] == 1)
        #expect(counts[FetchKey(messageID: "m1", variant: .original)] == 1)
        #expect(controller.page(for: 1).status == .ready && controller.page(for: 1).displayed?.width == 64)

        // 2. Original failure on a prefetched neighbor falls back to .previewOnly without re-fetching .thumbnail.
        var failCounts: [FetchKey: Int] = [:]
        let failingGallery = PresentedChatImage(
            images: attachments, initialIndex: 0, previews: [0: png(width: 12)]
        ) { _, id, variant in
            failCounts[FetchKey(messageID: id, variant: variant), default: 0] += 1
            if id == "m1", variant == .original { throw GatewayError.disconnected }
            return self.png(width: variant == .thumbnail ? 24 : 64)
        }
        let failingController = ChatGalleryController(gallery: failingGallery)
        await failingController.activate(selection: 0)
        await failingController.activate(selection: 1)
        #expect(failCounts[FetchKey(messageID: "m1", variant: .thumbnail)] == 1)
        #expect(failCounts[FetchKey(messageID: "m1", variant: .original)] == 1)
        #expect(failingController.page(for: 1).status == .previewOnly)
        #expect(failingController.page(for: 1).displayed?.width == 24)
    }

    private struct FetchKey: Hashable {
        let messageID: String
        let variant: GatewayImageVariant
    }

    private struct MediaCall: Equatable {
        let source: String
        let messageID: String
        let variant: GatewayImageVariant
    }

    private func png(width: Int, height: Int? = nil) -> Data {
        let size = CGSize(width: width, height: height ?? width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
