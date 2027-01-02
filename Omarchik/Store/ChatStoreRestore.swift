import Foundation

extension ChatStore {
    func open(_ key: String) async {
        guard selectedKey != key else { return }
        setSelectedKey(key)
        openGeneration += 1
        let generation = openGeneration
        let version = connectionVersion
        diagnostics.record(.session(key))
        await restoreTranscript(key, openGeneration: generation)
        guard selectedKey == key, connectionVersion == version, openGeneration == generation, !Task.isCancelled else {
            return
        }
        await coalescedRefresh(key)
        guard selectedKey == key, connectionVersion == version, openGeneration == generation, !Task.isCancelled else {
            return
        }
        var current = chats[key] ?? Chat()
        if !current.hasCompletedInitialLoad {
            current.hasCompletedInitialLoad = true
            chats[key] = current
        }
    }

    func close(_ key: String) {
        guard selectedKey == key else { return }
        setSelectedKey(nil)
        openGeneration += 1
        cancelLocalSendIntent(for: key)
    }

    func restoreTranscript(_ key: String, openGeneration: Int? = nil) async {
        guard !(chats[key]?.hasBaseline ?? false), !isIncognito(key), let context = cacheContext else { return }
        let version = connectionVersion
        let cached = await readCachedTranscript(key, context)
        guard !Task.isCancelled, connectionVersion == version, cacheContext == context, !isIncognito(key),
            !(chats[key]?.hasBaseline ?? false)
        else { return }
        if let openGeneration {
            guard selectedKey == key, self.openGeneration == openGeneration else { return }
        }
        guard let cached else { return }
        var current = chats[key] ?? Chat()
        current.applyCachedBaseline(cached)
        chats[key] = current
        syncSessionPreviewFromHistory(for: key)
    }

    func persist(_ chat: Chat, for key: String) async {
        guard !isIncognito(key), let context = cacheContext else { return }
        let hasProvisional = !chat.provisionalMessageIDs.isEmpty
        let snapshot = CachedTranscript(
            messages: chat.messages, deltaCursor: hasProvisional ? nil : chat.deltaCursor,
            olderPage: chat.olderPage,
            forceReplaceWindow: (chat.forceReplaceWindow || hasProvisional) ? true : nil
        )
        await cache.storeTranscript(snapshot, for: key, in: context)
    }

    func recordIncognitoFlags(_ list: [ChatSession]) async {
        let keys = list.compactMap { $0.incognito == true ? $0.key : nil }
        guard !keys.isEmpty else { return }
        incognitoKeys.formUnion(keys)
        onIncognitoSessionsRecorded?(Set(keys))
        if let context = cacheContext {
            await cache.markIncognito(keys, in: context)
        }
    }

    func isIncognito(_ key: String) -> Bool {
        if !OfflineChatCache.isCacheable(key) || incognitoKeys.contains(key) { return true }
        return sessions.first(where: { $0.key == key })?.incognito == true
    }
}
