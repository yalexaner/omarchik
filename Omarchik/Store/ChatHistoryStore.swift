import Foundation

extension ChatStore {
    private struct RefreshContext {
        let version: UUID
        let ticket: UUID
        let requestEpoch: Int
        let reconcileRun: Bool
        let ambiguousAttemptsAtRequest: Set<UUID>
        let ambiguousRunIDsAtRequest: Set<String>
        let ambiguousUserKeysAtRequest: Set<String>
    }

    private struct LatestHistoryResult {
        let history: ChatHistory
        let replacesWindow: Bool
        let authTail: ChatHistory?
    }

    static let blockedOriginsKey = "cache.blocked.origins"

    func loadSessions(offset: Int) async {
        guard connectionState == .connected, !replacingCredentials else { return }
        let connVersion = connectionVersion
        let version = UUID()
        listVersion = version
        setLoadingSessions(true)
        defer { if listVersion == version { setLoadingSessions(false) } }
        do {
            let result = try await gateway.listSessions(offset: offset)
            guard connectionVersion == connVersion, !replacingCredentials else { return }
            await recordIncognitoFlags(result.sessions)
            guard connectionVersion == connVersion, listVersion == version, !Task.isCancelled else { return }
            let visible = result.sessions.filter { $0.archived != true }
            setSessionList(visible, offset: offset, nextOffset: result.nextOffset)
            await persistSessions(version: connVersion)
        } catch {
            if listVersion == version, !Task.isCancelled { setSessionsError(error.localizedDescription) }
        }
    }

    func isCacheBlocked(for endpoint: GatewayEndpoint) -> Bool {
        let blocked = Set(defaults.stringArray(forKey: Self.blockedOriginsKey) ?? [])
        return blocked.contains(OfflineChatCache.digest(endpoint.origin))
    }

    func blockCache(for endpoint: GatewayEndpoint) {
        var blocked = Set(defaults.stringArray(forKey: Self.blockedOriginsKey) ?? [])
        blocked.insert(OfflineChatCache.digest(endpoint.origin))
        defaults.set(Array(blocked).sorted(), forKey: Self.blockedOriginsKey)
        if self.endpoint?.origin == endpoint.origin {
            cacheContext = nil
            if !hasLoadedServerSessions { setSessions([]) }
        }
    }

    func unblockCache(for endpoint: GatewayEndpoint) {
        var blocked = Set(defaults.stringArray(forKey: Self.blockedOriginsKey) ?? [])
        if blocked.remove(OfflineChatCache.digest(endpoint.origin)) != nil {
            defaults.set(Array(blocked).sorted(), forKey: Self.blockedOriginsKey)
        }
    }

    func activateCache(for endpoint: GatewayEndpoint, replacingCredentials: Bool, version: UUID) async throws {
        guard !isCacheBlocked(for: endpoint) else {
            if self.endpoint == endpoint, connectionVersion == version { cacheContext = nil }
            return
        }
        do {
            let context = try await cache.activate(endpoint, replacingCredentials: replacingCredentials)
            await replayIncognitoFlags(into: context, endpoint: endpoint, version: version)
            guard self.endpoint == endpoint, connectionVersion == version, !isCacheBlocked(for: endpoint) else {
                if self.endpoint == endpoint, connectionVersion == version { cacheContext = nil }
                return
            }
            cacheContext = context
            if hasLoadedServerSessions {
                await persistSessions(version: version)
            } else if sessions.isEmpty {
                let restored = await cache.sessions(in: context)
                let stillActive =
                    self.endpoint == endpoint && connectionVersion == version
                    && cacheContext == context && !isCacheBlocked(for: endpoint)
                if stillActive, !hasLoadedServerSessions, sessions.isEmpty {
                    setSessions(restored)
                }
            }
        } catch {
            if self.endpoint == endpoint, connectionVersion == version { cacheContext = nil }
            if replacingCredentials { throw error }
        }
    }

    private func replayIncognitoFlags(
        into context: OfflineChatCache.Context, endpoint: GatewayEndpoint, version: UUID
    ) async {
        var replayed: Set<String> = []
        while self.endpoint == endpoint, connectionVersion == version, !isCacheBlocked(for: endpoint) {
            let pending = incognitoKeys.subtracting(replayed)
            if pending.isEmpty { break }
            await cache.markIncognito(Array(pending), in: context)
            replayed.formUnion(pending)
        }
    }

    func persistSessions(version: UUID? = nil) async {
        if let version, connectionVersion != version { return }
        guard let context = cacheContext else { return }
        await cache.storeSessions(sessions, in: context)
    }

    func loadOlderMessages(_ key: String) async {
        guard connectionState == .connected, let initial = chats[key], !initial.loading,
            initial.olderPage != nil
        else { return }
        while let existing = refreshTasks[key] {
            await existing.task.value
        }
        guard connectionState == .connected, refreshTasks[key] == nil, let current = chats[key],
            !current.loading, let page = current.olderPage
        else { return }
        let version = connectionVersion
        let workerID = UUID()
        let task = Task<Void, Never> { [weak self] in
            await self?.runLoadOlder(key, page: page, version: version, workerID: workerID)
        }
        refreshTasks[key] = RefreshTask(id: workerID, task: task)
        await task.value
    }

    private func runLoadOlder(_ key: String, page: HistoryPage, version: UUID, workerID: UUID) async {
        guard connectionVersion == version, connectionState == .connected,
            refreshTasks[key]?.id == workerID, !Task.isCancelled
        else {
            if refreshTasks[key]?.id == workerID { refreshTasks.removeValue(forKey: key) }
            return
        }
        let ticket = UUID()
        chats[key]?.historyRequest = ticket
        chats[key]?.loading = true
        chats[key]?.historyError = nil
        var needsResetRefresh = false
        do {
            let history = try await gateway.history(for: key, page: page)
            guard connectionVersion == version, var current = chats[key],
                current.historyRequest == ticket, !Task.isCancelled
            else {
                finishHistory(key, ticket: ticket)
                if refreshTasks[key]?.id == workerID { refreshTasks.removeValue(forKey: key) }
                return
            }
            if history.windowReset == true {
                current.olderPage = nil
                current.deltaCursor = nil
                current.forceReplaceWindow = true
                chats[key] = current
                await persist(current, for: key)
                needsResetRefresh =
                    connectionVersion == version && chats[key]?.historyRequest == ticket && !Task.isCancelled
            } else {
                current.prepend(history, after: page)
                chats[key] = current
                await persist(current, for: key)
            }
        } catch {
            if !Task.isCancelled, chats[key]?.historyRequest == ticket {
                chats[key]?.historyError = error.localizedDescription
            }
        }
        finishHistory(key, ticket: ticket)
        finishLoadOlder(key, workerID: workerID, version: version, needsResetRefresh: needsResetRefresh)
    }

    private func finishLoadOlder(_ key: String, workerID: UUID, version: UUID, needsResetRefresh: Bool) {
        if needsResetRefresh {
            var intent = pendingRefreshIntents[key] ?? RefreshIntent()
            intent.merge(RefreshIntent(reconcileRun: true, includeSessions: false))
            pendingRefreshIntents[key] = intent
        }
        let canFollowUp = connectionVersion == version && connectionState == .connected && !Task.isCancelled
        if canFollowUp, let next = pendingRefreshIntents.removeValue(forKey: key) {
            if next.includeSessions { triggerSessionsRefresh() }
            let nextID = UUID()
            let followUp = Task { [weak self] in
                guard let self else { return }
                await self.runCoalescedRefresh(
                    for: key, id: nextID, version: version, initialReconcileRun: next.reconcileRun
                )
            }
            refreshTasks[key] = RefreshTask(id: nextID, task: followUp)
            return
        }
        if refreshTasks[key]?.id == workerID { refreshTasks.removeValue(forKey: key) }
    }

    func refreshHistory(_ key: String, reconcileRun: Bool = true) async {
        guard connectionState == .connected else { return }
        let version = connectionVersion
        let requestEpoch = linkEpoch
        var chat = chat(key)
        let ticket = UUID()
        let runAtRequest = chat.run
        let finishedIDsAtRequest = Set(chat.finishedReplies.flatMap { [$0.reply.id, $0.reply.logicalID] })
        let ambiguousTurns = chat.localTurns.filter { $0.state == .ambiguous }
        let positiveKeys = chat.positiveEvidenceKeys(forAmbiguousTurns: ambiguousTurns)
        chat.historyRequest = ticket
        chat.loading = true
        chats[key] = chat
        defer { finishHistory(key, ticket: ticket) }
        let ctx = RefreshContext(
            version: version, ticket: ticket, requestEpoch: requestEpoch,
            reconcileRun: reconcileRun,
            ambiguousAttemptsAtRequest: Set(ambiguousTurns.map(\.attemptID)),
            ambiguousRunIDsAtRequest: positiveKeys.runIDs,
            ambiguousUserKeysAtRequest: positiveKeys.userKeys
        )
        do {
            let fetched = try await latestHistory(for: key, current: chat, ctx: ctx)
            guard connectionVersion == version, linkEpoch == requestEpoch, var current = chats[key],
                current.historyRequest == ticket, !Task.isCancelled
            else { return }
            let scheduleFollowUp = applyFetchedHistory(
                fetched, into: &current, runAtRequest: runAtRequest,
                finishedIDsAtRequest: finishedIDsAtRequest, ctx: ctx
            )
            chats[key] = current
            if connectionVersion == version, linkEpoch == requestEpoch {
                await persist(current, for: key)
                if connectionVersion == version, linkEpoch == requestEpoch, scheduleFollowUp {
                    scheduleRefresh(key, reconcileRun: true)
                }
            }
        } catch {
            let stillCurrent =
                !Task.isCancelled && connectionVersion == version
                && linkEpoch == requestEpoch && chats[key]?.historyRequest == ticket
            if stillCurrent { chats[key]?.historyError = error.localizedDescription }
        }
    }

    private func applyFetchedHistory(
        _ fetched: LatestHistoryResult, into current: inout Chat, runAtRequest: StreamingReply?,
        finishedIDsAtRequest: Set<String>, ctx: RefreshContext
    ) -> Bool {
        current.historyError = nil
        if fetched.replacesWindow { current.forceReplaceWindow = true }
        let effectiveActiveRun = fetched.authTail?.inFlightRun ?? fetched.history.inFlightRun
        current.applyHistory(
            fetched.history, finishedIDsAtRequest: finishedIDsAtRequest,
            ambiguousAttemptsAtRequest: ctx.ambiguousAttemptsAtRequest,
            inFlightRunID: effectiveActiveRun?.runId
        )
        let canReconcileRun =
            ctx.reconcileRun
            && (fetched.history.kind != "delta" || fetched.history.inFlightRun != nil || fetched.authTail != nil)
        var inferredEnd = false
        var preservedFallback: StreamingReply?
        if let authTail = fetched.authTail {
            let tailResult = reconcileAuthTail(
                authTail, into: &current, finishedIDsAtRequest: finishedIDsAtRequest, ctx: ctx
            )
            inferredEnd = tailResult.inferredEnd
            preservedFallback = tailResult.preservedFallback
        }
        let scheduleFollowUp = reconcileHistory(
            &current, activeRun: effectiveActiveRun, runAtRequest: runAtRequest,
            reconcileRun: canReconcileRun, requestEpoch: ctx.requestEpoch, inferredAbsence: inferredEnd
        )
        if let authTail = fetched.authTail {
            current.reconcileLocalTurns(
                authoritativeTail: true,
                completeAuthoritativeTail: authTail.isCompleteAuthoritativeTail,
                inFlightRunID: effectiveActiveRun?.runId,
                ambiguousAttemptsAtRequest: ctx.ambiguousAttemptsAtRequest,
                legacyTailMessages: authTail.messages ?? []
            )
        }
        if let preservedFallback {
            let stillActive =
                current.run.map {
                    $0.id == preservedFallback.id || $0.logicalID == preservedFallback.logicalID
                } == true
            if !stillActive {
                if !inferredEnd {
                    current.markCompleted(id: preservedFallback.id, logicalID: preservedFallback.logicalID)
                }
                current.recordFinishedReply(preservedFallback)
                if let successorID = current.run?.id, !successorID.isEmpty {
                    current.recordSuccessorRun(successorID)
                }
            }
        }
        return scheduleFollowUp
    }

    private func reconcileAuthTail(
        _ authTail: ChatHistory, into current: inout Chat,
        finishedIDsAtRequest: Set<String>, ctx: RefreshContext
    ) -> (inferredEnd: Bool, preservedFallback: StreamingReply?) {
        var inferredEnd = false
        var preservedFallback: StreamingReply?
        let tailMessages = authTail.messages ?? []
        if !ctx.ambiguousRunIDsAtRequest.isEmpty {
            let ambiguousRows = tailMessages.filter {
                current.matchesAmbiguousEvidence(
                    $0, candidateRunIDs: ctx.ambiguousRunIDsAtRequest, expectedUserKeys: ctx.ambiguousUserKeysAtRequest
                )
            }
            if !ambiguousRows.isEmpty { current.applyProvisionalTailTerminals(ambiguousRows) }
            current.recordCompletedProvenTerminals(
                for: ctx.ambiguousRunIDsAtRequest, inFlightRunID: authTail.inFlightRun?.runId,
                legacyTailMessages: tailMessages
            )
        }
        if let liveRun = current.run {
            let candidates = Set([liveRun.id, liveRun.logicalID].filter { !$0.isEmpty })
            let stillInFlight = authTail.inFlightRun.map { candidates.contains($0.runId) } == true
            if !stillInFlight {
                let tailTerminals = tailMessages.filter { Self.isTerminal($0, matching: candidates) }
                if !tailTerminals.isEmpty { current.applyProvisionalTailTerminals(tailTerminals) }
                let allTerminals = current.messages.filter { Self.isTerminal($0, matching: candidates) }
                inferredEnd = allTerminals.isEmpty && authTail.inFlightRun == nil
                preservedFallback = Self.fallbackReply(for: liveRun, terminals: allTerminals)
            }
        }
        current.reconcileFinishedReplies(
            inFlightRunID: authTail.inFlightRun?.runId,
            markRefreshedIDs: finishedIDsAtRequest,
            authoritativeAbsence: true
        )
        return (inferredEnd, preservedFallback)
    }

    private static func isTerminal(_ msg: ChatMessage, matching candidates: Set<String>) -> Bool {
        guard !msg.isOperationalNotice else { return false }
        let terminal =
            msg.isAuthoritativeTerminal(for: .final)
            || (msg.role == "assistant" && (msg.stopReason == "aborted" || msg.stopReason == "error"))
        guard terminal else { return false }
        if let rid = msg.runId, !rid.isEmpty { return candidates.contains(rid) }
        return msg.idempotencyKey.map { candidates.contains($0) } == true
    }

    private static func fallbackReply(for liveRun: StreamingReply, terminals: [ChatMessage]) -> StreamingReply? {
        let hasLiveProse = !liveRun.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasLiveProse, !terminals.contains(where: \.hasVisibleProse) else { return nil }
        var preserved = liveRun
        let stop = terminals.last?.stopReason
        preserved.endState = stop == "aborted" ? .aborted : (stop == "error" ? .error : .final)
        return preserved
    }

    private func latestHistory(
        for key: String, current: Chat, ctx: RefreshContext
    ) async throws -> LatestHistoryResult {
        guard let cursor = current.deltaCursor, !current.forceReplaceWindow else {
            let tail = try await gateway.history(for: key, page: .tail)
            return LatestHistoryResult(history: tail, replacesWindow: current.forceReplaceWindow, authTail: nil)
        }
        let result = try await gateway.history(for: key, page: .delta(cursor))
        let isValidDelta =
            result.kind == "delta" && result.messages != nil
            && result.deltaCursor != nil && result.windowReset != true
        if !isValidDelta {
            guard connectionVersion == ctx.version, linkEpoch == ctx.requestEpoch, var invalidated = chats[key],
                invalidated.historyRequest == ctx.ticket, !Task.isCancelled
            else { throw CancellationError() }
            invalidated.deltaCursor = nil
            invalidated.olderPage = nil
            invalidated.forceReplaceWindow = true
            chats[key] = invalidated
            await persist(invalidated, for: key)
            guard connectionVersion == ctx.version, linkEpoch == ctx.requestEpoch,
                chats[key]?.historyRequest == ctx.ticket, !Task.isCancelled
            else { throw CancellationError() }
            let tail = try await gateway.history(for: key, page: .tail)
            return LatestHistoryResult(history: tail, replacesWindow: true, authTail: nil)
        }
        let hasEmptyAborted = current.finishedReplies.contains {
            $0.reply.endState == .aborted && $0.reply.finalMessage == nil && $0.reply.text.isEmpty
        }
        let hasAmbiguousLocal = current.localTurns.contains { $0.state == .ambiguous }
        let needsAuthTail =
            ctx.reconcileRun && result.inFlightRun == nil
            && (current.run != nil || hasEmptyAborted || hasAmbiguousLocal)
        if needsAuthTail {
            guard connectionVersion == ctx.version, linkEpoch == ctx.requestEpoch,
                chats[key]?.historyRequest == ctx.ticket, !Task.isCancelled
            else { throw CancellationError() }
            let authTail = try? await gateway.history(for: key, page: .tail)
            return LatestHistoryResult(history: result, replacesWindow: false, authTail: authTail)
        }
        return LatestHistoryResult(history: result, replacesWindow: false, authTail: nil)
    }
}
