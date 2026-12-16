import Foundation

extension ChatStore {
    func handle(_ update: GatewayUpdate) {
        switch update {
        case .connection(let state, let policy):
            let previous = connectionState
            setConnectionState(state, policy: policy)
            if state != .connected { setProbing(false) }
            if state == .connected {
                hasConnectedThisSession = true
                endReconnectGrace()
                servedForegroundEpoch = activatedForegroundEpoch
                linkEpoch += 1
                refreshActiveSessionsOnReconnect()
            } else if state == .connecting, previous == .connected, hasConnectedThisSession {
                startReconnectGrace()
            } else if state != .connecting {
                endReconnectGrace()
            }
        case .probing(let active):
            setProbing(active)
        case .foregroundAlive:
            guard connectionState == .connected, activatedForegroundEpoch > servedForegroundEpoch else { return }
            servedForegroundEpoch = activatedForegroundEpoch
            refreshActiveSessionsOnReconnect()
        case .chat(let event):
            apply(event)
        }
    }

    private func refreshActiveSessionsOnReconnect() {
        scheduleRefresh(selectedKey, includeSessions: true)
        for key in chats.keys where key != selectedKey {
            let hasPending = chats[key]?.finishedReplies.isEmpty == false
            if chats[key]?.run != nil || hasPending {
                scheduleRefresh(key, includeSessions: false, reconcileRun: true)
            }
        }
    }

    func coalescedRefresh(_ key: String, reconcileRun: Bool = true) async {
        scheduleRefresh(key, includeSessions: false, reconcileRun: reconcileRun)
        await refreshTasks[key]?.task.value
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

    private func triggerSessionsRefresh() {
        scheduledSessionsRefreshCount += 1
        Task { [weak self] in await self?.refreshSessions() }
    }

    private func runCoalescedRefresh(for key: String, id: UUID, version: UUID, initialReconcileRun: Bool) async {
        var reconcileRun = initialReconcileRun
        while true {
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
        guard selectedKey == key || chats[key]?.run != nil else { return }
        var chat = chat(key)
        if chat.matchesCompletedRun(event.runId) { return }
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

    func refreshHistory(_ key: String, reconcileRun: Bool = true) async {
        guard connectionState == .connected else { return }
        let version = connectionVersion
        let requestEpoch = linkEpoch
        var chat = chat(key)
        let ticket = UUID()
        let runAtRequest = chat.run
        let finishedIDsAtRequest = Set(chat.finishedReplies.flatMap { [$0.reply.id, $0.reply.logicalID] })
        chat.historyRequest = ticket
        chat.loading = true
        chats[key] = chat
        defer { finishHistory(key, ticket: ticket) }
        do {
            let history = try await gateway.history(for: key)
            guard connectionVersion == version, linkEpoch == requestEpoch, var current = chats[key],
                current.historyRequest == ticket, !Task.isCancelled
            else { return }
            current.historyError = nil
            current.applyHistory(history, finishedIDsAtRequest: finishedIDsAtRequest)
            let scheduleFollowUp = reconcileHistory(
                &current, activeRun: history.inFlightRun, runAtRequest: runAtRequest,
                reconcileRun: reconcileRun, requestEpoch: requestEpoch
            )
            chats[key] = current
            if scheduleFollowUp { scheduleRefresh(key, reconcileRun: true) }
        } catch {
            if !Task.isCancelled, chats[key]?.historyRequest == ticket {
                chats[key]?.historyError = error.localizedDescription
            }
        }
    }

    private func reconcileHistory(
        _ current: inout Chat, activeRun: ChatHistory.ActiveRun?,
        runAtRequest: StreamingReply?, reconcileRun: Bool, requestEpoch: Int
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
            current.reconcileRun(activeRun)
            return false
        }
        guard let live = current.run, current.run != runAtRequest, live.hasDelta else { return false }
        if let activeRun, live.id == activeRun.runId || live.logicalID == activeRun.runId {
            current.run?.sessionAbortable = activeRun.sessionAbortable == true
            if live.sawReplaceInLinkEpoch != requestEpoch, !live.text.isEmpty {
                if activeRun.text.count > live.text.count, activeRun.text.hasSuffix(live.text) {
                    current.run?.text = activeRun.text
                    return false
                }
                if let req = runAtRequest, !req.text.isEmpty, req.id == live.id || req.logicalID == live.id {
                    let canMerge =
                        activeRun.text.count > req.text.count && activeRun.text.hasSuffix(req.text)
                        && live.text.hasPrefix(req.text)
                    if canMerge {
                        current.run?.text = String(activeRun.text.dropLast(req.text.count)) + live.text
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
}
