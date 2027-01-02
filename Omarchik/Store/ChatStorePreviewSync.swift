import Foundation

extension ChatStore {
    func resolveAndApplySessionList(
        _ visible: [ChatSession],
        offset: Int,
        nextOffset: Int?,
        connVersion: UUID,
        listToken: UUID
    ) async {
        var cachedSummaries: [String: ChatHistoryPreviewSummary] = [:]
        if let context = cacheContext {
            for session in visible {
                guard chats[session.key] == nil, !isIncognito(session.key),
                    let raw = session.lastMessagePreview,
                    ChatPreviewResolver.isModelFallbackPreviewText(raw)
                else { continue }
                if let cached = await readCachedTranscript(session.key, context) {
                    cachedSummaries[session.key] = ChatPreviewResolver.summary(for: cached.messages)
                }
                guard connectionVersion == connVersion, listVersion == listToken,
                    !replacingCredentials, !Task.isCancelled
                else { return }
            }
        }
        guard connectionVersion == connVersion, listVersion == listToken,
            !replacingCredentials, !Task.isCancelled
        else { return }

        let existingByKey = Dictionary(uniqueKeysWithValues: sessions.map { ($0.key, $0) })
        let loadedKeys = Set(sessions.map(\.key))
        var resolvedVisible: [ChatSession] = []
        resolvedVisible.reserveCapacity(visible.count)
        var nextProvenance = offset == 0 ? [:] : previewProvenance

        for session in visible {
            if offset > 0, loadedKeys.contains(session.key) {
                resolvedVisible.append(session)
                continue
            }
            let context = ChatPreviewResolver.IncomingContext(
                previousSession: existingByKey[session.key],
                previousProvenance: previewProvenance[session.key],
                loadedSummary: chats[session.key].map { ChatPreviewResolver.summary(for: $0) },
                cachedSummary: cachedSummaries[session.key]
            )
            let resolution = ChatPreviewResolver.resolveIncomingSession(session, context: context)
            resolvedVisible.append(resolution.session)
            nextProvenance[session.key] = resolution.provenance
        }
        previewProvenance = nextProvenance
        setSessionList(resolvedVisible, offset: offset, nextOffset: nextOffset)
        await persistSessions(version: connVersion)
    }

    func restoreSanitizedCachedSessions(
        _ restored: [ChatSession], endpoint: GatewayEndpoint, version: UUID, context: OfflineChatCache.Context
    ) async {
        var cachedSummaries: [String: ChatHistoryPreviewSummary] = [:]
        for session in restored {
            guard !isIncognito(session.key),
                let raw = session.lastMessagePreview,
                ChatPreviewResolver.isModelFallbackPreviewText(raw)
            else { continue }
            if let cached = await readCachedTranscript(session.key, context) {
                cachedSummaries[session.key] = ChatPreviewResolver.summary(for: cached.messages)
            }
            guard self.endpoint == endpoint, connectionVersion == version,
                cacheContext == context, !isCacheBlocked(for: endpoint), !hasLoadedServerSessions, sessions.isEmpty
            else { return }
        }
        guard self.endpoint == endpoint, connectionVersion == version,
            cacheContext == context, !isCacheBlocked(for: endpoint), !hasLoadedServerSessions, sessions.isEmpty
        else { return }

        var sanitized: [ChatSession] = []
        var nextProvenance: [String: ChatPreviewSource] = [:]
        for session in restored {
            let incomingContext = ChatPreviewResolver.IncomingContext(
                previousSession: nil,
                previousProvenance: nil,
                loadedSummary: chats[session.key].map { ChatPreviewResolver.summary(for: $0) },
                cachedSummary: cachedSummaries[session.key]
            )
            let resolution = ChatPreviewResolver.resolveIncomingSession(session, context: incomingContext)
            sanitized.append(resolution.session)
            nextProvenance[session.key] = resolution.provenance
        }
        previewProvenance = nextProvenance
        setSessions(sanitized)
    }

    @discardableResult
    func syncSessionPreviewFromHistory(for key: String) -> Bool {
        guard let index = sessions.firstIndex(where: { $0.key == key }), let chat = chats[key] else { return false }
        let summary = ChatPreviewResolver.summary(for: chat)
        guard
            let resolution = ChatPreviewResolver.resolveHistoryUpdate(
                session: sessions[index], currentProvenance: previewProvenance[key], summary: summary
            )
        else { return false }
        let changed = sessions[index].lastMessagePreview != resolution.session.lastMessagePreview
        previewProvenance[key] = resolution.provenance
        if changed {
            var updated = sessions
            updated[index] = resolution.session
            setSessions(updated)
        }
        return changed
    }
}
