import Foundation
import Synchronization
import Testing

@testable import Omarchik

struct OfflineCacheBudgetTests {
    @Test func overwritesCountOnceAndTrimAcrossOriginsKeepsExclusionMarker() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cache-budget-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = OfflineChatCache(root: root, totalLimit: 10)
        let endpointA = try GatewayEndpoint("wss://a.example.com")
        let endpointB = try GatewayEndpoint("wss://b.example.com")
        let source = "media://inbound/fixture.png"
        let ctxA = try await cache.activate(endpointA, replacingCredentials: false)
        await cache.markIncognito("private", in: ctxA)
        await cache.storeThumbnail(
            Data(repeating: 1, count: 6), source: source, sessionKey: "s", messageID: "a", in: ctxA)
        await cache.storeThumbnail(Data([1, 1]), source: source, sessionKey: "s", messageID: "a", in: ctxA)
        let ctxB = try await cache.activate(endpointB, replacingCredentials: false)
        await cache.storeThumbnail(
            Data(repeating: 2, count: 7), source: source, sessionKey: "s", messageID: "b", in: ctxB)
        let nextA = try await cache.activate(endpointA, replacingCredentials: false)
        #expect(await cache.thumbnail(source: source, sessionKey: "s", messageID: "a", in: nextA) == Data([1, 1]))
        await cache.storeThumbnail(Data([3, 3]), source: source, sessionKey: "s", messageID: "c", in: nextA)
        #expect(await cache.thumbnail(source: source, sessionKey: "s", messageID: "a", in: nextA) == nil)
        #expect(await cache.thumbnail(source: source, sessionKey: "s", messageID: "c", in: nextA) == Data([3, 3]))
        let nextB = try await cache.activate(endpointB, replacingCredentials: false)
        #expect(await cache.thumbnail(source: source, sessionKey: "s", messageID: "b", in: nextB)?.count == 7)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        #expect(files?.compactMap { $0 as? URL }.contains { $0.lastPathComponent == "excluded-sessions.json" } == true)
    }

    @Test func removedNewerFileDoesNotCauseEvictionOfAnOlderValidFile() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cache-missing-\(UUID())")
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let older = root.appending(path: "older")
        let newer = root.appending(path: "newer")
        let incoming = root.appending(path: "incoming")
        var budget = OfflineCacheFileBudget(root: root, limit: 10, excludedName: "excluded-sessions.json")
        try Data([1, 1]).write(to: older)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: older.path)
        budget.didWrite(older, size: 2)
        try Data(repeating: 2, count: 7).write(to: newer)
        budget.didWrite(newer, size: 7)
        try manager.removeItem(at: newer)
        try Data([3, 3]).write(to: incoming)
        budget.didWrite(incoming, size: 2)
        #expect(manager.fileExists(atPath: older.path))
        #expect(manager.fileExists(atPath: incoming.path))
    }

    @Test func provisionalInventoryFindsRecoveredFileAndRestoresGlobalTrim() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "cache-recover-\(UUID())")
        let first = root.appending(path: "origin-a")
        let other = root.appending(path: "origin-b")
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: first, withIntermediateDirectories: true)
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        let recovered = other.appending(path: "recover")
        let valid = first.appending(path: "valid")
        let incoming = first.appending(path: "incoming")
        let latest = first.appending(path: "latest")
        let exclusion = other.appending(path: "excluded-sessions.json")
        try Data(repeating: 1, count: 7).write(to: recovered)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: recovered.path)
        try Data(repeating: 2, count: 5).write(to: valid)
        try Data(repeating: 0, count: 20).write(to: exclusion)
        let attempts = Mutex(0)
        let retainedReads = Mutex(0)
        let metadata: @Sendable (URL, Set<URLResourceKey>) throws -> URLResourceValues = { url, keys in
            if url.lastPathComponent == valid.lastPathComponent { retainedReads.withLock { $0 += 1 } }
            if url.lastPathComponent == recovered.lastPathComponent {
                let attempt = attempts.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 { throw CocoaError(.fileReadNoPermission) }
            }
            return try url.resourceValues(forKeys: keys)
        }
        var budget = OfflineCacheFileBudget(
            root: root, limit: 10, excludedName: exclusion.lastPathComponent, readMetadata: metadata)
        try Data([3, 3]).write(to: incoming)
        budget.didWrite(incoming, size: 2)
        #expect(manager.fileExists(atPath: recovered.path))
        try Data([4, 4]).write(to: latest)
        budget.didWrite(latest, size: 2)
        #expect(attempts.withLock { $0 } == 2)
        #expect(!manager.fileExists(atPath: recovered.path))
        #expect([valid, incoming, latest, exclusion].allSatisfy { manager.fileExists(atPath: $0.path) })
        budget.didWrite(latest, size: 2)
        #expect(retainedReads.withLock { $0 } == 2)
        #expect(manager.fileExists(atPath: valid.path))
    }

    @Test func excludesSessionsAndMediaWhileMarkerRecoversAfterFolderSwitch() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cache-privacy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let endpointA = try GatewayEndpoint("wss://a.example.com")
        let endpointB = try GatewayEndpoint("wss://b.example.com")
        let cache = OfflineChatCache(root: root)
        let ctxA = try await cache.activate(endpointA, replacingCredentials: false)
        await cache.markIncognito("already-private", in: ctxA)
        let source = "media://inbound/fixture.png"
        let snapshot = CachedTranscript(
            messages: [ChatMessage(role: "assistant", content: [.text("Fixture")])],
            deltaCursor: nil, olderPage: nil
        )
        await cache.storeSessions([ChatSession(key: "newly-private")], in: ctxA)
        await cache.storeTranscript(snapshot, for: "newly-private", in: ctxA)
        await cache.storeThumbnail(Data([1]), source: source, sessionKey: "newly-private", messageID: "m", in: ctxA)
        let marker = try #require(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
                .first { $0.lastPathComponent == "excluded-sessions.json" }
        )
        let valid = try Data(contentsOf: marker)
        try Data("{corrupt".utf8).write(to: marker, options: .atomic)
        #expect(await cache.sessions(in: ctxA).isEmpty)
        await cache.markIncognito("newly-private", in: ctxA)
        _ = try await cache.activate(endpointB, replacingCredentials: false)
        try valid.write(to: marker, options: .atomic)
        let context = try await cache.activate(endpointA, replacingCredentials: false)
        #expect(await cache.sessions(in: context).isEmpty)
        #expect(await cache.transcript(for: "newly-private", in: context) == nil)
        let image = await cache.thumbnail(source: source, sessionKey: "newly-private", messageID: "m", in: context)
        #expect(image == nil)
    }

    @Test func schemaVersionThreeForcesV2ReplacementAndPreservesDeliveryMirror() async throws {
        #expect(CachedTranscript.currentSchemaVersion == 3)
        let notice = ChatMessage(
            role: "assistant", id: "seq10", content: [.text("Model switched.")],
            idempotencyKey: "model-fallback:1", runId: "r1", stopReason: "stop",
            provider: "openclaw", model: "delivery-mirror",
            deliveryMirror: DeliveryMirror(kind: "model-fallback", fromModel: "A", toModel: "B", reason: "auth")
        )

        var v2Chat = Chat()
        let v2Snapshot = CachedTranscript(
            messages: [notice], deltaCursor: "d2", olderPage: .older("o2"), schemaVersion: 2
        )
        v2Chat.applyCachedBaseline(v2Snapshot)
        #expect(v2Chat.forceReplaceWindow == true)
        #expect(v2Chat.deltaCursor == nil)
        #expect(v2Chat.olderPage == nil)

        let root = FileManager.default.temporaryDirectory.appending(path: "cache-v3-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = OfflineChatCache(root: root)
        let ctx = try await cache.activate(try GatewayEndpoint("wss://example.com"), replacingCredentials: false)
        await cache.storeTranscript(
            CachedTranscript(messages: [notice], deltaCursor: "d3", olderPage: .older("o3")),
            for: "s-v3", in: ctx
        )
        let loaded = try #require(await cache.transcript(for: "s-v3", in: ctx))
        #expect(loaded.schemaVersion == 3)
        #expect(loaded.messages == [notice])
        #expect(loaded.messages.first?.isOperationalNotice == true)

        var v3Chat = Chat()
        v3Chat.applyCachedBaseline(loaded)
        #expect(v3Chat.forceReplaceWindow == false)
        #expect(v3Chat.deltaCursor == "d3")
        #expect(v3Chat.olderPage == .older("o3"))
    }
}
