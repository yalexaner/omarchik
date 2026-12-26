import Foundation

struct InferredEndedRun: Equatable {
    let id: String
    let logicalID: String
    let sequence: Int
}

extension Chat {
    func inferredEndedRun(matching id: String) -> InferredEndedRun? {
        inferredEndedRuns.last { $0.id == id || $0.logicalID == id }
    }

    func matchesInferredEndedRun(_ id: String) -> Bool {
        inferredEndedRun(matching: id) != nil
    }

    mutating func markInferredEnded(id: String, logicalID: String, sequence: Int) {
        inferredEndedRuns.removeAll {
            $0.id == id || $0.logicalID == id || $0.id == logicalID || $0.logicalID == logicalID
        }
        inferredEndedRuns.append(InferredEndedRun(id: id, logicalID: logicalID, sequence: sequence))
        if inferredEndedRuns.count > Self.maxCompletedRunIDs {
            inferredEndedRuns.removeFirst(inferredEndedRuns.count - Self.maxCompletedRunIDs)
        }
    }

    mutating func clearInferredEnded(matching id: String) {
        inferredEndedRuns.removeAll { $0.id == id || $0.logicalID == id }
    }

    mutating func upgradeFinishedReply(_ stream: StreamingReply) {
        let candidates = Set([stream.id, stream.logicalID].filter { !$0.isEmpty })
        if let idx = finishedReplies.lastIndex(where: {
            candidates.contains($0.reply.id) || candidates.contains($0.reply.logicalID)
        }) {
            var updated = stream
            if updated.text.isEmpty { updated.text = finishedReplies[idx].reply.text }
            if updated.activityBlocks.isEmpty { updated.activityBlocks = finishedReplies[idx].reply.activityBlocks }
            finishedReplies[idx].reply = updated
            finishedReplies[idx].refreshedAfterTerminal = false
            reconcileFinishedReplies()
            return
        }
        recordFinishedReply(stream)
    }
}

extension ChatStore {
    func handle(_ update: GatewayUpdate, endpoint observedEndpoint: GatewayEndpoint? = nil, attempt: UUID? = nil) {
        switch update {
        case .connection(let state, let policy):
            handleConnectionUpdate(state, policy: policy, endpoint: observedEndpoint, attempt: attempt)
        case .probing(let active):
            setProbing(active)
        case .foregroundAlive:
            guard connectionState == .connected, activatedForegroundEpoch > servedForegroundEpoch else { return }
            servedForegroundEpoch = activatedForegroundEpoch
            refreshActiveSessionsOnReconnect()
        case .chat(let event):
            apply(event)
        case .sessionMessage(let sessionKey, let message):
            applySessionMessage(sessionKey: sessionKey, message: message)
        case .authRejected(let scopeMismatch):
            handleAuthRejected(scopeMismatch: scopeMismatch)
        }
    }

    private func handleConnectionUpdate(
        _ state: ConnectionState, policy: GatewayPolicy, endpoint observedEndpoint: GatewayEndpoint?, attempt: UUID?
    ) {
        let previous = connectionState
        setConnectionState(state, policy: policy)
        if state != .connected { setProbing(false) }
        if state == .connected {
            handleConnected(for: observedEndpoint ?? endpoint, attempt: attempt)
        } else if state == .connecting, previous == .connected, hasConnectedThisSession {
            startReconnectGrace()
        } else if state != .connecting {
            endReconnectGrace()
        }
    }

    private func handleConnected(for connectedEndpoint: GatewayEndpoint?, attempt: UUID?) {
        hasConnectedThisSession = true
        endReconnectGrace()
        servedForegroundEpoch = activatedForegroundEpoch
        linkEpoch += 1
        guard let connectedEndpoint, endpoint == connectedEndpoint, credentialAttempt == attempt else {
            refreshActiveSessionsOnReconnect()
            return
        }
        clearNeedsSetup()
        clearScopeUpgradeRequired(for: connectedEndpoint)
        unblockCache(for: connectedEndpoint)
        if cacheContext == nil {
            let version = connectionVersion
            Task { [weak self] in
                guard let self, self.endpoint == connectedEndpoint, self.connectionVersion == version,
                    self.credentialAttempt == attempt
                else { return }
                try? await self.activateCache(for: connectedEndpoint, replacingCredentials: false, version: version)
            }
        }
        refreshActiveSessionsOnReconnect()
    }

    func recordAuthRejection(for rejectedEndpoint: GatewayEndpoint, attempt: UUID?, scopeMismatch: Bool = false) {
        if rejectedEndpoint.origin == endpoint?.origin, let attempt, attempt != credentialAttempt { return }
        blockCache(for: rejectedEndpoint)
        if scopeMismatch { markScopeUpgradeRequired(for: rejectedEndpoint) }
    }

    func startReconnectGrace() {
        graceTask?.cancel()
        graceTask = nil
        let token = UUID()
        graceToken = token
        setReconnectGrace(true)
        guard isSceneActive else { return }
        let version = connectionVersion
        let duration = reconnectGraceDuration
        let sleeper = graceSleeper
        graceTask = Task { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            guard let self, self.connectionVersion == version, self.graceToken == token else { return }
            self.setReconnectGrace(false)
            self.graceTask = nil
        }
    }

    func pauseReconnectGrace() {
        graceTask?.cancel()
        graceTask = nil
        graceToken = UUID()
        let shouldPreserveGrace =
            reconnectGraceActive || (connectionState == .connected && hasConnectedThisSession)
        setReconnectGrace(shouldPreserveGrace)
    }

    func endReconnectGrace() {
        graceTask?.cancel()
        graceTask = nil
        graceToken = UUID()
        setReconnectGrace(false)
    }

    private func handleAuthRejected(scopeMismatch: Bool) {
        if let rejectedEndpoint = endpoint {
            blockCache(for: rejectedEndpoint)
            if scopeMismatch { markScopeUpgradeRequired(for: rejectedEndpoint) }
        }
        resetChats()
        requireSetup()
    }

    private func refreshActiveSessionsOnReconnect() {
        scheduleRefresh(selectedKey, includeSessions: true)
        for key in chats.keys where key != selectedKey {
            let hasPending = chats[key]?.finishedReplies.isEmpty == false
            let hasAmbiguousLocal = chats[key]?.localTurns.contains { $0.state == .ambiguous } == true
            if chats[key]?.run != nil || hasPending || hasAmbiguousLocal {
                scheduleRefresh(key, includeSessions: false, reconcileRun: true)
            }
        }
    }

    func coalescedRefresh(_ key: String, reconcileRun: Bool = true) async {
        scheduleRefresh(key, includeSessions: false, reconcileRun: reconcileRun)
        while let active = refreshTasks[key] {
            await active.task.value
        }
    }

    func scheduleRefresh(_ key: String?, includeSessions: Bool = false, reconcileRun: Bool = true) {
        guard let key else {
            if includeSessions { triggerSessionsRefresh() }
            return
        }
        if refreshTasks[key] != nil {
            var intent = pendingRefreshIntents[key] ?? RefreshIntent()
            intent.merge(RefreshIntent(reconcileRun: reconcileRun, includeSessions: includeSessions))
            pendingRefreshIntents[key] = intent
            return
        }
        var initial = RefreshIntent(reconcileRun: reconcileRun, includeSessions: includeSessions)
        if let leftover = pendingRefreshIntents.removeValue(forKey: key) { initial.merge(leftover) }
        if initial.includeSessions { triggerSessionsRefresh() }
        let id = UUID()
        let version = connectionVersion
        let task = Task<Void, Never> { [weak self] in
            await self?.runCoalescedRefresh(
                for: key, id: id, version: version, initialReconcileRun: initial.reconcileRun
            )
        }
        refreshTasks[key] = RefreshTask(id: id, task: task)
    }

    func triggerSessionsRefresh() {
        scheduledSessionsRefreshCount += 1
        Task { [weak self] in await self?.refreshSessions() }
    }

    func runCoalescedRefresh(for key: String, id: UUID, version: UUID, initialReconcileRun: Bool) async {
        var reconcileRun = initialReconcileRun
        while connectionVersion == version, connectionState == .connected, !Task.isCancelled {
            await refreshHistory(key, reconcileRun: reconcileRun)
            guard connectionVersion == version, connectionState == .connected, !Task.isCancelled else { break }
            guard let next = pendingRefreshIntents.removeValue(forKey: key) else { break }
            if next.includeSessions { triggerSessionsRefresh() }
            reconcileRun = next.reconcileRun
        }
        if refreshTasks[key]?.id == id { refreshTasks.removeValue(forKey: key) }
    }

    private func apply(_ event: ChatEvent) {
        let key = event.sessionKey
        let hasInferred = chats[key]?.matchesInferredEndedRun(event.runId) == true
        guard selectedKey == key || chats[key]?.run != nil || hasInferred else { return }
        var chat = chat(key)
        if handleNoticeOrCompletedEvent(event, in: chat) { return }
        if let ended = chat.inferredEndedRun(matching: event.runId) {
            applyDelayedTerminal(event, for: ended, in: &chat, key: key)
            return
        }
        if let run = chat.run, run.id != event.runId && run.logicalID != event.runId {
            if chat.sending {
                chat.sawConflictingEventDuringSend = true
                chats[key] = chat
            }
            return
        }
        var stream = chat.run ?? StreamingReply(id: event.runId)
        if event.seq <= stream.sequence { return }
        stream.apply(event, linkEpoch: linkEpoch)
        if stream.isTerminal {
            chat.run = nil
            chat.abortError = nil
            chat.abortErrorRunID = nil
            chat.markCompleted(id: stream.id, logicalID: stream.logicalID)
            if event.state == .error {
                chat.error = event.errorMessage ?? "The assistant couldn’t finish this reply."
            }
            chat.recordFinishedReply(stream)
        } else {
            chat.run = stream
        }
        chats[key] = chat
        if stream.isTerminal { scheduleRefresh(key, includeSessions: true, reconcileRun: true) }
    }

    private func handleNoticeOrCompletedEvent(_ event: ChatEvent, in chat: Chat) -> Bool {
        let key = event.sessionKey
        if let notice = event.message, notice.isOperationalNotice {
            let matchesActiveRun = chat.run.map { $0.id == event.runId || $0.logicalID == event.runId } == true
            if matchesActiveRun || shouldRefreshNotice(notice, key: key, chat: chat, runID: event.runId) {
                scheduleRefresh(key, includeSessions: false, reconcileRun: false)
            }
            return true
        }
        guard chat.matchesCompletedRun(event.runId) else { return false }
        if event.state == .final, shouldRefreshTrailingFinal(for: key, chat: chat, runID: event.runId) {
            scheduleRefresh(key, includeSessions: false, reconcileRun: false)
        }
        return true
    }

    private func applySessionMessage(sessionKey: String, message: ChatMessage) {
        guard message.isOperationalNotice, selectedKey == sessionKey || chats[sessionKey]?.run != nil else { return }
        scheduleRefresh(sessionKey, includeSessions: false, reconcileRun: false)
    }

    private func shouldRefreshTrailingFinal(for key: String, chat: Chat, runID: String) -> Bool {
        let entries = chat.candidateRunIDs(for: runID).map { "\(key)\u{1F}\($0)" }
        guard !entries.contains(where: trailingFinalRefreshedRuns.contains) else { return false }
        trailingFinalRefreshedRuns.append(contentsOf: entries)
        if trailingFinalRefreshedRuns.count > 64 {
            trailingFinalRefreshedRuns.removeFirst(trailingFinalRefreshedRuns.count - 64)
        }
        return true
    }

    private func shouldRefreshNotice(_ notice: ChatMessage, key: String, chat: Chat, runID: String) -> Bool {
        let id = [notice.id, notice.idempotencyKey].compactMap { $0 }.first { !$0.isEmpty }
        let token =
            id.map { "\($0)\u{1F}\(notice.deliveryMirror?.phase ?? "")" }
            ?? "\(notice.deliveryMirror?.kind ?? ""):\(notice.content)"
        let entries = chat.candidateRunIDs(for: runID).map { "\(key)\u{1F}\($0)\u{1F}\(token)" }
        guard !entries.contains(where: refreshedNoticeKeys.contains) else { return false }
        refreshedNoticeKeys.append(contentsOf: entries)
        if refreshedNoticeKeys.count > 64 { refreshedNoticeKeys.removeFirst(refreshedNoticeKeys.count - 64) }
        return true
    }

    private func applyDelayedTerminal(
        _ event: ChatEvent, for ended: InferredEndedRun, in chat: inout Chat, key: String
    ) {
        guard event.seq > ended.sequence, event.message?.isOperationalNotice != true else { return }
        switch event.state {
        case .final, .aborted, .error:
            break
        case .status, .delta:
            return
        }
        var stream = StreamingReply(id: ended.id, logicalID: ended.logicalID)
        stream.apply(event, linkEpoch: linkEpoch)
        chat.clearInferredEnded(matching: event.runId)
        chat.markCompleted(id: ended.id, logicalID: ended.logicalID)
        if event.state == .error {
            chat.error = event.errorMessage ?? "The assistant couldn’t finish this reply."
        }
        chat.upgradeFinishedReply(stream)
        chats[key] = chat
        scheduleRefresh(key, includeSessions: true, reconcileRun: true)
    }

    func reconcileHistory(
        _ current: inout Chat, activeRun: ChatHistory.ActiveRun?,
        runAtRequest: StreamingReply?, reconcileRun: Bool, requestEpoch: Int,
        inferredAbsence: Bool = false
    ) -> Bool {
        guard reconcileRun else { return false }
        if current.sending {
            current.deferredReconcile = true
            return false
        }
        let sameRun =
            current.run != nil && activeRun != nil
            && (current.run?.id == activeRun?.runId || current.run?.logicalID == activeRun?.runId)
        let statusOnlyChange =
            sameRun && current.run?.text == runAtRequest?.text
            && current.run?.hasDelta == runAtRequest?.hasDelta
            && current.run?.sawReplaceInLinkEpoch == runAtRequest?.sawReplaceInLinkEpoch
            && current.run?.sawReplaceInLinkEpoch != requestEpoch
        let emptyStatus = runAtRequest == nil && current.run?.hasDelta == false
        if current.run == runAtRequest || (sameRun && emptyStatus) || statusOnlyChange {
            current.reconcileRun(activeRun, inferredAbsence: inferredAbsence)
            return false
        }
        guard let live = current.run, current.run != runAtRequest, live.hasDelta else { return false }
        if let activeRun, live.id == activeRun.runId || live.logicalID == activeRun.runId {
            current.run?.sessionAbortable = activeRun.sessionAbortable == true
            if live.sawReplaceInLinkEpoch != requestEpoch, !live.text.isEmpty {
                if activeRun.text.count > live.text.count, activeRun.text.hasSuffix(live.text) {
                    current.run?.replaceReconciledText(activeRun.text)
                    return false
                }
                if let req = runAtRequest, !req.text.isEmpty, req.id == live.id || req.logicalID == live.id {
                    let canMerge =
                        activeRun.text.count > req.text.count && activeRun.text.hasSuffix(req.text)
                        && live.text.hasPrefix(req.text)
                    if canMerge {
                        current.run?.replaceReconciledText(String(activeRun.text.dropLast(req.text.count)) + live.text)
                        return false
                    }
                }
            }
        }
        let needsFollowUp =
            live.sawReplaceInLinkEpoch != requestEpoch
            && current.reconnectFollowUpLinkEpoch != requestEpoch
        if needsFollowUp {
            current.reconnectFollowUpLinkEpoch = requestEpoch
            return true
        }
        return false
    }

    func finishHistory(_ key: String, ticket: UUID) {
        if chats[key]?.historyRequest == ticket { chats[key]?.loading = false }
    }

    func abort(session key: String) async {
        guard connectionState == .connected, !isProbing,
            let run = chats[key]?.run, chats[key]?.stopping == false
        else { return }
        let version = connectionVersion
        chats[key]?.stopping = true
        defer { if connectionVersion == version { chats[key]?.stopping = false } }
        do {
            let result = try await gateway.abort(session: key, runID: run.id, sessionScoped: run.sessionAbortable)
            guard connectionVersion == version else { return }
            chats[key]?.abortError = nil
            chats[key]?.abortErrorRunID = nil
            if !result.aborted { scheduleRefresh(key, reconcileRun: true) }
        } catch {
            let matchesRun = chats[key]?.run.map { $0.id == run.id || $0.logicalID == run.id } == true
            if connectionVersion == version, matchesRun {
                chats[key]?.abortError = error.localizedDescription
                chats[key]?.abortErrorRunID = run.id
            }
        }
    }
}
