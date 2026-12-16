import Foundation
import Testing

@testable import Omarchik

@Suite(.serialized)
struct OfflineCacheAndHistoryTests {
    @Test func offlineCacheScopesByURLGuardsGenerationExcludesIncognitoAndClearsCursorsOnTrim() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cache-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = OfflineChatCache(root: root, documentLimit: 900, thumbnailLimit: 512, totalLimit: 1_500)
        let epA = try GatewayEndpoint("wss://example.com/a")

        let ctxA = try await cache.activate(epA, replacingCredentials: false)
        // Pre-populate normal-looking key (transcript + thumbnail), then flag incognito -> must purge both!
        let normalSecret = "agent:main:ios:normal-key"
        let secretMsg = ChatMessage(role: "user", id: "m1", content: [.text("secret")])
        await cache.storeTranscript(
            CachedTranscript(messages: [secretMsg], deltaCursor: "c1", olderPage: nil),
            for: normalSecret, in: ctxA
        )
        await cache.storeThumbnail(
            Data([1, 2, 3]), source: "s", sessionKey: normalSecret, messageID: "m1", in: ctxA
        )
        #expect(await cache.transcript(for: normalSecret, in: ctxA) != nil)
        #expect(await cache.thumbnail(source: "s", sessionKey: normalSecret, messageID: "m1", in: ctxA) != nil)
        let allFiles: () -> [URL] = {
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL } ?? []
        }
        let beforeTranscripts = allFiles().filter {
            $0.pathExtension == "json" && $0.lastPathComponent != "sessions.json"
        }
        let beforeImages = allFiles().filter { $0.pathExtension == "image" }
        let transcriptURL = try #require(beforeTranscripts.first)
        let imageURL = try #require(beforeImages.first)

        let sessions = [
            ChatSession(key: "agent:main:ios:chat-1", title: "Normal"),
            ChatSession(key: normalSecret, title: "Flagged Incognito", incognito: true),
            ChatSession(key: " Agent:Main:Web:Incognito-99 ", title: "Key Incognito")
        ]
        await cache.storeSessions(sessions, in: ctxA)
        let loadedSessions = await cache.sessions(in: ctxA)
        #expect(loadedSessions.map(\.key) == ["agent:main:ios:chat-1"])
        #expect(!FileManager.default.fileExists(atPath: transcriptURL.path))
        #expect(!FileManager.default.fileExists(atPath: imageURL.path))

        // Flagged normal-looking key is purged from disk even after a fresh cache actor reactivation.
        let freshCache = OfflineChatCache(root: root)
        let freshCtxA = try await freshCache.activate(epA, replacingCredentials: false)
        #expect(await freshCache.transcript(for: normalSecret, in: freshCtxA) == nil)
        #expect(
            await freshCache.thumbnail(source: "s", sessionKey: normalSecret, messageID: "m1", in: freshCtxA) == nil)
        // Flagged normal-looking key is now blocked for future transcript & thumbnail writes (verified on disk first).
        await cache.storeTranscript(
            CachedTranscript(messages: [secretMsg], deltaCursor: "c2", olderPage: nil),
            for: normalSecret, in: ctxA
        )
        #expect(!cachedFileNames(under: root).contains("\(OfflineChatCache.digest(normalSecret)).json"))
        #expect(await cache.transcript(for: normalSecret, in: ctxA) == nil)
        await cache.storeThumbnail(Data([1, 2, 3]), source: "s", sessionKey: normalSecret, messageID: "m1", in: ctxA)
        #expect(!cachedFileNames(under: root).contains { $0.hasPrefix("\(OfflineChatCache.digest(normalSecret))-") })
        #expect(await cache.thumbnail(source: "s", sessionKey: normalSecret, messageID: "m1", in: ctxA) == nil)
    }

    @Test func offlineCacheScopesByURLGuardsGenerationAndClearsCursorsOnTrim() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cache-scope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = OfflineChatCache(root: root, documentLimit: 900, thumbnailLimit: 512, totalLimit: 1_500)
        let epA = try GatewayEndpoint("wss://example.com/a")
        let epB = try GatewayEndpoint("wss://example.com/b")
        let ctxA = try await cache.activate(epA, replacingCredentials: false)

        // Trimming transcript over documentLimit clears deltaCursor and olderPage.
        let largeMessages = (1...20).map { idx in
            ChatMessage(role: "assistant", id: "m-\(idx)", content: [.text(String(repeating: "x", count: 80))])
        }
        await cache.storeTranscript(
            CachedTranscript(messages: largeMessages, deltaCursor: "d-1", olderPage: .older("o-1")),
            for: "s-trim", in: ctxA
        )
        let trimmed = try #require(await cache.transcript(for: "s-trim", in: ctxA))
        #expect(trimmed.messages.count < largeMessages.count)
        #expect(trimmed.deltaCursor == nil)
        #expect(trimmed.olderPage == nil)
        #expect(trimmed.forceReplaceWindow == true)
        #expect(trimmed.schemaVersion == CachedTranscript.currentSchemaVersion)

        await cache.storeSessions([ChatSession(key: "s-valid")], in: ctxA)
        let ctxB = try await cache.activate(epB, replacingCredentials: false)
        let bTranscript = await cache.transcript(for: "s-trim", in: ctxB)
        #expect(await cache.sessions(in: ctxB).isEmpty && bTranscript == nil)
        await cache.storeSessions([ChatSession(key: "stale")], in: ctxA)
        let ctxARead = try await cache.activate(epA, replacingCredentials: false)
        let aSessions = await cache.sessions(in: ctxARead).map(\.key)
        let aTranscript = await cache.transcript(for: "s-trim", in: ctxARead)
        #expect(aSessions == ["s-valid"] && aTranscript != nil)
        _ = try await cache.activate(epA, replacingCredentials: true)
        let ctxA2 = try await cache.activate(epA, replacingCredentials: false)
        #expect(await cache.transcript(for: "s-trim", in: ctxA2) == nil)
    }
    @MainActor
    @Test(.timeLimit(.minutes(1))) func realRestoreTranscriptUpgradesV1AndRemovesStalePrefix() async throws {
        try await StoreHarness.withConnected { harness in
            let context = try #require(harness.store.cacheContext)

            // Write a real v1 transcript on disk with stale prefix [stale-0, m1] and old cursors.
            let stale = ChatMessage(role: "assistant", id: "stale-0", content: [.text("Stale prefix")])
            let overlap = ChatMessage(role: "assistant", id: "m1", content: [.text("Old m1")])
            let legacyV1 = CachedTranscript(
                messages: [stale, overlap], deltaCursor: "old-delta", olderPage: .older("old-page"), schemaVersion: nil
            )
            await harness.cache.storeTranscript(legacyV1, for: "s-v1", in: context)
            harness.overwriteV1Transcript(legacyV1)

            // Call actual restoreTranscript: displays offline, clears cursors, sets forceReplaceWindow.
            await harness.store.restoreTranscript("s-v1")
            #expect(harness.store.chat("s-v1").messages.map(\.id) == ["stale-0", "m1"])
            #expect(harness.store.chat("s-v1").deltaCursor == nil)
            #expect(harness.store.chat("s-v1").olderPage == nil)
            #expect(harness.store.chat("s-v1").forceReplaceWindow == true)

            // First online .tail overlaps at index 1 (m1), yet MUST replace window and drop stale-0.
            let refreshTask = Task { await harness.store.refreshChat("s-v1") }
            let tailReq = try await harness.nextRequest(method: "chat.history")
            let freshM1 = """
                {"role":"assistant","id":"m1","stopReason":"stop",
                "__openclaw":{"runId":"r1"},"content":[{"type":"text","text":"Fresh m1"}]}
                """
            let freshM2 = #"{"role":"assistant","id":"m2","content":[{"type":"text","text":"New m2"}]}"#
            harness.replyJSON(
                id: tailReq.id,
                payload: #"{"messages":[\#(freshM1),\#(freshM2)],"deltaCursor":"d-new","hasMore":false}"#
            )
            await refreshTask.value
            #expect(harness.store.chat("s-v1").messages.map(\.id) == ["m1", "m2"])
            #expect(harness.store.chat("s-v1").forceReplaceWindow == false)
            #expect(harness.store.chat("s-v1").deltaCursor == "d-new")
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func deltaWindowResetInvalidatesImmediatelyEvenIfFallbackFails() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let tailReq = try await harness.nextRequest(method: "chat.history")
            let msg1 = #"{"role":"assistant","id":"m1","content":[{"type":"text","text":"First"}]}"#
            harness.replyJSON(
                id: tailReq.id,
                payload: #"{"messages":[\#(msg1)],"deltaCursor":"d1","olderCursor":"o1","hasMore":true}"#
            )
            await openTask.value
            #expect(harness.store.chat("s1").deltaCursor == "d1")
            #expect(harness.store.chat("s1").olderPage == .older("o1"))

            // Delta returns windowReset == true WITH otherwise valid messages/deltaCursor; fallback .tail FAILS.
            let resetTask = Task { await harness.store.refreshChat("s1") }
            let deltaReq = try await harness.nextRequest(method: "chat.history")
            #expect(deltaReq.cursor == "d1" && deltaReq.offset == nil && deltaReq.limit == nil)
            harness.replyJSON(
                id: deltaReq.id,
                payload: #"{"kind":"delta","messages":[\#(msg1)],"deltaCursor":"d2","windowReset":true}"#
            )
            let failedFallback = try await harness.nextRequest(method: "chat.history")
            #expect(failedFallback.cursor == nil && failedFallback.offset == 0 && failedFallback.limit == 40)
            harness.replyError(id: failedFallback.id)
            await resetTask.value

            // Cursors must already be invalidated and persisted on disk despite fallback failure.
            #expect(harness.store.chat("s1").deltaCursor == nil)
            #expect(harness.store.chat("s1").olderPage == nil)
            #expect(harness.store.chat("s1").forceReplaceWindow == true)
            let ctx = try #require(harness.store.cacheContext)
            let persisted = try #require(await harness.cache.transcript(for: "s1", in: ctx))
            #expect(persisted.deltaCursor == nil)
            #expect(persisted.forceReplaceWindow == true)

            // Next retry fetches replacing .tail cleanly.
            let retryTask = Task { await harness.store.refreshChat("s1") }
            let retryTail = try await harness.nextRequest(method: "chat.history")
            let msg3 = #"{"role":"assistant","id":"m3","content":[{"type":"text","text":"Recovered"}]}"#
            harness.replyJSON(
                id: retryTail.id,
                payload: #"{"messages":[\#(msg3)],"deltaCursor":"d3","hasMore":false}"#
            )
            await retryTask.value
            #expect(harness.store.chat("s1").messages.map(\.id) == ["m3"])
            #expect(harness.store.chat("s1").forceReplaceWindow == false)
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func deltaAppendRetainsOlderCursorAndLoadOlderResetRefreshesTail() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let tailReq = try await harness.nextRequest(method: "chat.history")
            let msg1 = #"{"role":"assistant","id":"m1","content":[{"type":"text","text":"First"}]}"#
            harness.replyJSON(
                id: tailReq.id,
                payload: #"{"messages":[\#(msg1)],"deltaCursor":"d1","olderCursor":"o1","hasMore":true}"#
            )
            await openTask.value
            #expect(harness.store.chat("s1").deltaCursor == "d1")
            #expect(harness.store.chat("s1").olderPage == .older("o1"))

            // Delta catch-up appends m2 and preserves olderCursor.
            let deltaTask = Task { await harness.store.refreshChat("s1") }
            let deltaReq = try await harness.nextRequest(method: "chat.history")
            #expect(deltaReq.cursor == "d1" && deltaReq.offset == nil && deltaReq.limit == nil)
            let msg2 = #"{"role":"assistant","id":"m2","content":[{"type":"text","text":"Second"}]}"#
            harness.replyJSON(
                id: deltaReq.id,
                payload: #"{"kind":"delta","messages":[\#(msg2)],"deltaCursor":"d2"}"#
            )
            await deltaTask.value
            #expect(harness.store.chat("s1").messages.map(\.id) == ["m1", "m2"])
            #expect(harness.store.chat("s1").olderPage == .older("o1"))
            #expect(harness.store.chat("s1").deltaCursor == "d2")

            // loadOlderMessages returning windowReset == true invalidates anchors and triggers fresh .tail.
            let olderTask = Task { await harness.store.loadOlderMessages("s1") }
            let olderReq = try await harness.nextRequest(method: "chat.history")
            #expect(olderReq.cursor == "o1" && olderReq.offset == nil && olderReq.limit == 40)
            harness.replyJSON(id: olderReq.id, payload: #"{"messages":[],"windowReset":true}"#)
            await olderTask.value
            let freshTailReq = try await harness.nextRequest(method: "chat.history")
            #expect(freshTailReq.cursor == nil && freshTailReq.offset == 0 && freshTailReq.limit == 40)
            let msg3 = #"{"role":"assistant","id":"m3","content":[{"type":"text","text":"Fresh"}]}"#
            harness.replyJSON(
                id: freshTailReq.id,
                payload: #"{"messages":[\#(msg3)],"deltaCursor":"d3","hasMore":false}"#
            )
            try await harness.waitUntil {
                harness.store.chat("s1").messages.map(\.id) == ["m3"] && !harness.store.chat("s1").loading
            }
            #expect(harness.store.chat("s1").olderPage == nil)
            #expect(harness.store.chat("s1").deltaCursor == "d3")
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func sameURLCredentialReplacementClearsInMemoryState() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let req = try await harness.nextRequest(method: "chat.history")
            let msg1 = #"{"role":"assistant","id":"m1","content":[{"type":"text","text":"Old user"}]}"#
            harness.replyJSON(id: req.id, payload: #"{"messages":[\#(msg1)],"deltaCursor":"d1"}"#)
            await openTask.value
            #expect(harness.store.chat("s1").messages.count == 1)

            // Reconnect to the SAME URL with a new bootstrap token -> must reset memory & cursors.
            try await harness.store.connect(address: "wss://example.com", token: "REDACTED_NEW_TOKEN")
            #expect(harness.store.chat("s1").messages.isEmpty)
            #expect(harness.store.chat("s1").deltaCursor == nil)
            #expect(harness.store.sessions.isEmpty)
        }
    }

    @Test func replaceTailPrependAndDeltaPreserveDistinctCollidingAndMissingIDs() throws {
        let firstX = ChatMessage(role: "assistant", id: "x", content: [.text("A")])
        let secondX = ChatMessage(role: "assistant", id: "x", content: [.text("B")])
        let third = ChatMessage(role: "assistant", id: "y", content: [.text("C")])
        let noID = ChatMessage(role: "assistant", id: nil, content: [.text("D")])

        // replaceTail: [A(x), B(x)] + tail [B(x), C(y)] must keep A(x).
        var chat = Chat()
        chat.messages = [firstX, secondX]
        let tailHistory = try JSONDecoder().decode(
            ChatHistory.self, from: Data(#"{"messages":[],"hasMore":false}"#.utf8)
        )
        chat.replaceTail(with: [secondX, third], from: tailHistory)
        #expect(chat.messages == [firstX, secondX, third])

        // prepend: prepending A(x) and nil-ID row onto [B(x)] must keep both A(x) and B(x).
        var prepChat = Chat()
        prepChat.messages = [secondX]
        let encodedOlder = try JSONEncoder().encode([firstX, noID, secondX])
        let encodedText = try #require(String(bytes: encodedOlder, encoding: .utf8))
        let olderJSON = #"{"messages":\#(encodedText),"hasMore":false}"#
        let olderHistory = try JSONDecoder().decode(ChatHistory.self, from: Data(olderJSON.utf8))
        prepChat.prepend(olderHistory, after: .older("o1"))
        #expect(prepChat.messages == [firstX, noID, secondX])

        // applyDelta: preserves colliding IDs and updates unique IDs in place.
        var deltaChat = Chat()
        deltaChat.messages = [firstX, secondX]
        deltaChat.applyDelta([firstX, noID])
        #expect(deltaChat.messages == [firstX, secondX, noID])

        // replaceTail with overlapping offset keeps conservative retained boundary.
        var offsetChat = Chat()
        offsetChat.messages = [firstX, secondX]
        offsetChat.olderPage = .offset(80)
        let offsetHistory = try JSONDecoder().decode(
            ChatHistory.self, from: Data(#"{"messages":[],"hasMore":true,"nextOffset":40}"#.utf8)
        )
        offsetChat.replaceTail(with: [secondX, third], from: offsetHistory)
        #expect(offsetChat.olderPage == .offset(80))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func deltaWithoutInFlightRunFetchesTailAndPreservesLiveRun() async throws {
        try await StoreHarness.withConnected { harness in
            let openTask = Task { await harness.store.open("s1") }
            let tailReq = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: tailReq.id, payload: #"{"messages":[],"deltaCursor":"d1","hasMore":false}"#)
            await openTask.value

            harness.emitChat(session: "s1", runId: "r-live", seq: 1, state: "delta", deltaText: "Working")
            try await harness.waitUntil { harness.store.chat("s1").run?.text == "Working" }

            // 1) Auxiliary tail succeeds: delta applies and live run text stays preserved.
            let refresh1 = Task { await harness.store.refreshChat("s1") }
            let delta1 = try await harness.nextRequest(method: "chat.history")
            let msgD1 = #"{"role":"assistant","id":"m-d1","content":[{"type":"text","text":"Delta 1"}]}"#
            harness.replyJSON(id: delta1.id, payload: #"{"kind":"delta","messages":[\#(msgD1)],"deltaCursor":"d2"}"#)
            let tail1 = try await harness.nextRequest(method: "chat.history")
            let runJSON = #"{"runId":"r-live","text":"Working","sessionAbortable":false}"#
            harness.replyJSON(id: tail1.id, payload: #"{"messages":[],"inFlightRun":\#(runJSON)}"#)
            await refresh1.value
            #expect(harness.store.chat("s1").messages.map(\.id) == ["m-d1"])
            #expect(harness.store.chat("s1").run?.text == "Working")

            // 2) Auxiliary tail fails: valid delta still applies and preserves active run.
            let refresh2 = Task { await harness.store.refreshChat("s1") }
            let delta2 = try await harness.nextRequest(method: "chat.history")
            let msgD2 = #"{"role":"assistant","id":"m-d2","content":[{"type":"text","text":"Delta 2"}]}"#
            harness.replyJSON(id: delta2.id, payload: #"{"kind":"delta","messages":[\#(msgD2)],"deltaCursor":"d3"}"#)
            let tail2 = try await harness.nextRequest(method: "chat.history")
            harness.replyError(id: tail2.id)
            await refresh2.value
            #expect(harness.store.chat("s1").messages.map(\.id) == ["m-d1", "m-d2"])
            #expect(harness.store.chat("s1").deltaCursor == "d3")
            #expect(harness.store.chat("s1").run?.text == "Working")

            // 3) Empty aborted reply triggers auxiliary tail absence check and clears overlay.
            harness.store.chats["s1"]?.run = nil
            harness.emitChat(session: "s1", runId: "r-empty", seq: 1, state: "aborted")
            let abortDelta = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: abortDelta.id, payload: #"{"kind":"delta","messages":[],"deltaCursor":"d4"}"#)
            let abortTail = try await harness.nextRequest(method: "chat.history")
            harness.replyJSON(id: abortTail.id, payload: #"{"messages":[],"hasMore":false}"#)
            try await harness.waitUntil { !harness.store.chat("s1").loading }
            #expect(harness.store.chat("s1").finishedReplies.isEmpty)
        }
    }

    @Test func durableIncognitoExclusionSurvivesFreshCacheInstance() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "omarchik-incog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = try GatewayEndpoint("wss://example.com")
        let cache1 = OfflineChatCache(root: root)
        let ctx1 = try await cache1.activate(endpoint, replacingCredentials: false)
        let msg = ChatMessage(role: "assistant", id: "m1", content: [.text("Secret")])
        await cache1.storeSessions([ChatSession(key: "plain-key", title: "Private")], in: ctx1)
        let snap = CachedTranscript(messages: [msg], deltaCursor: "d1", olderPage: nil)
        await cache1.storeTranscript(snap, for: "plain-key", in: ctx1)
        await cache1.markIncognito("plain-key", in: ctx1)
        let sessionsURL = try #require(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.first { $0.lastPathComponent == "sessions.json" }
        )
        let rawSessions = try #require(String(bytes: Data(contentsOf: sessionsURL), encoding: .utf8))
        #expect(!rawSessions.contains("plain-key"))
        try Data("{corrupt".utf8).write(to: sessionsURL, options: .atomic)
        await cache1.markIncognito("corrupt-key", in: ctx1)
        #expect(!FileManager.default.fileExists(atPath: sessionsURL.path))
        // Fresh actor reads persisted exclusion marker; switching gateways isolates exclusions (A -> B -> A).
        let endpointB = try GatewayEndpoint("wss://other.example.com")
        let cache2 = OfflineChatCache(root: root)
        let ctxA = try await cache2.activate(endpoint, replacingCredentials: false)
        #expect(await cache2.sessions(in: ctxA).isEmpty)
        #expect(await cache2.transcript(for: "plain-key", in: ctxA) == nil)
        let ctxB = try await cache2.activate(endpointB, replacingCredentials: false)
        await cache2.storeSessions([ChatSession(key: "plain-key")], in: ctxB)
        await cache2.storeTranscript(snap, for: "plain-key", in: ctxB)
        #expect(await cache2.sessions(in: ctxB).map(\.key) == ["plain-key"])
        #expect(await cache2.transcript(for: "plain-key", in: ctxB) != nil)
        let ctxA2 = try await cache2.activate(endpoint, replacingCredentials: false)
        #expect(await cache2.transcript(for: "plain-key", in: ctxA2) == nil)

        let markerURL = try #require(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
                .first { $0.lastPathComponent == "excluded-sessions.json" }
        )
        let validMarker = try Data(contentsOf: markerURL)
        try Data("{corrupt".utf8).write(to: markerURL, options: .atomic)
        await cache2.markIncognito("key-b", in: ctxA2)
        #expect(try Data(contentsOf: markerURL) == Data("{corrupt".utf8))
        _ = try await cache2.activate(endpointB, replacingCredentials: false)
        try validMarker.write(to: markerURL, options: .atomic)
        _ = try await cache2.activate(endpoint, replacingCredentials: false)
        let cache3 = OfflineChatCache(root: root)
        let ctxA3 = try await cache3.activate(endpoint, replacingCredentials: false)
        await cache3.storeTranscript(snap, for: "key-b", in: ctxA3)
        #expect(!cachedFileNames(under: root).contains("\(OfflineChatCache.digest("key-b")).json"))
        #expect(await cache3.transcript(for: "key-b", in: ctxA3) == nil)
    }
}
