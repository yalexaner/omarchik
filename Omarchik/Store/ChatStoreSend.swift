import Foundation

extension ChatStore {
    private struct SendAttempt {
        let key: String
        let draftID: UUID
        let runID: String
        let attemptID: UUID
        let version: UUID
        let priorAmbiguous: LocalUserTurn?
    }

    @discardableResult
    func send(text: String, images: [DraftImage], id: UUID, to key: String) async throws -> SendOutcome {
        guard connectionState == .connected, !isProbing else { throw GatewayError.disconnected }
        var chat = chat(key)
        guard chat.run == nil, !chat.sending else { throw GatewayError.rejected }
        let runID = id.uuidString
        if chat.matchesCompletedRun(runID) || chat.hasProvenTerminal(for: runID) {
            chat.markCompleted(id: runID)
            chat.setLocalTurnState(.accepted, for: runID)
            chat.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: nil)
            chat.error = nil
            chats[key] = chat
            return .accepted
        }
        let priorAmbiguous = chat.localTurns.last { $0.draftID == runID && $0.state == .ambiguous }
        let attempt = SendAttempt(
            key: key, draftID: id, runID: runID, attemptID: UUID(),
            version: connectionVersion, priorAmbiguous: priorAmbiguous
        )
        stageLocalSend(attempt, text: text, images: images, into: &chat)
        var sendFinished = false
        defer { if !sendFinished { finishSend(key, version: attempt.version, refresh: false) } }

        let attachments = try await encodeAttachmentsOrRollback(images: images, text: text, attempt: attempt)
        guard connectionVersion == attempt.version, connectionState == .connected, !isProbing else {
            rollbackLocalSend(attempt)
            throw GatewayError.disconnected
        }

        let outcome = try await dispatchSend(attempt, text: text, attachments: attachments)
        sendFinished = true
        if outcome != .staleConnection {
            let forceReconcile: Bool
            if case .ambiguous = outcome { forceReconcile = true } else { forceReconcile = false }
            finishSend(key, version: attempt.version, refresh: true, forceReconcile: forceReconcile)
        }
        return outcome
    }

    func consumeLocalSendIntent(_ attemptID: UUID) {
        if pendingLocalSendIntent?.attemptID == attemptID { pendingLocalSendIntent = nil }
    }

    func cancelLocalSendIntent(for sessionKey: String? = nil, attemptID: UUID? = nil) {
        guard let current = pendingLocalSendIntent else { return }
        if let attemptID, current.attemptID != attemptID { return }
        if let sessionKey, current.sessionKey != sessionKey { return }
        pendingLocalSendIntent = nil
    }

    private func stageLocalSend(_ attempt: SendAttempt, text: String, images: [DraftImage], into chat: inout Chat) {
        let localTurn = LocalUserTurn(
            draftID: attempt.runID, attemptID: attempt.attemptID, text: text, imagePreviews: images.map(\.data)
        )
        chat.error = nil
        chat.sending = true
        chat.upsertLocalTurn(localTurn)
        chats[attempt.key] = chat
        pendingLocalSendIntent = LocalSendIntent(
            sessionKey: attempt.key, attemptID: attempt.attemptID,
            draftID: attempt.runID, userPresentationID: localTurn.presentationID
        )
    }

    private func dispatchSend(
        _ attempt: SendAttempt, text: String, attachments: [ChatAttachment]
    ) async throws -> SendOutcome {
        let createdRun: Bool?
        do {
            createdRun = try beginRun(attempt.runID, in: attempt.key)
        } catch {
            rollbackLocalSend(attempt)
            throw error
        }
        guard let createdRun else {
            let activeRunID = chats[attempt.key]?.run?.id
            chats[attempt.key]?.setLocalTurnState(.accepted, for: attempt.runID)
            chats[attempt.key]?.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: activeRunID)
            return .accepted
        }
        do {
            let response = try await gateway.sendTracked(
                OutgoingMessage(id: attempt.draftID, text: text, attachments: attachments), to: attempt.key
            )
            guard connectionVersion == attempt.version else {
                cancelLocalSendIntent(attemptID: attempt.attemptID)
                return .staleConnection
            }
            chats[attempt.key]?.setLocalTurnState(.accepted, for: attempt.runID)
            if let confirmedID = response.runId {
                confirmSendRunID(confirmedID, for: attempt.runID, in: attempt.key)
            }
            let activeRunID = chats[attempt.key]?.run?.id
            chats[attempt.key]?.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: activeRunID)
            return .accepted
        } catch {
            return try handleSendDispatchError(error, attempt: attempt, createdRun: createdRun)
        }
    }

    private func handleSendDispatchError(
        _ error: any Error, attempt: SendAttempt, createdRun: Bool
    ) throws -> SendOutcome {
        guard connectionVersion == attempt.version else {
            cancelLocalSendIntent(attemptID: attempt.attemptID)
            return .staleConnection
        }
        if createdRun { clearUnstartedRun(attempt.runID, in: attempt.key) }
        if let dispatchError = error as? ChatSendDispatchError {
            if dispatchError.dispatched {
                chats[attempt.key]?.setLocalTurnState(.ambiguous, for: attempt.runID)
                return .ambiguous(dispatchError.underlying.localizedDescription)
            }
            rollbackLocalSend(attempt)
            throw dispatchError.underlying
        }
        rollbackLocalSend(attempt)
        throw error
    }

    private func encodeAttachmentsOrRollback(
        images: [DraftImage], text: String, attempt: SendAttempt
    ) async throws -> [ChatAttachment] {
        let policy = self.policy
        let diagnostics = self.diagnostics
        do {
            let attachments = try await Task.detached(priority: .userInitiated) {
                try ImageAttachments.encode(images, message: text, policy: policy, diagnostics: diagnostics)
            }.value
            try Task.checkCancellation()
            return attachments
        } catch {
            rollbackLocalSend(attempt)
            throw error
        }
    }

    private func rollbackLocalSend(_ attempt: SendAttempt) {
        cancelLocalSendIntent(attemptID: attempt.attemptID)
        guard connectionVersion == attempt.version else { return }
        if let prior = attempt.priorAmbiguous {
            chats[attempt.key]?.restoreAmbiguousLocalTurn(prior, replacingAttempt: attempt.attemptID)
        } else {
            chats[attempt.key]?.removeLocalTurn(draftID: attempt.runID)
        }
    }

    private func confirmSendRunID(_ confirmedID: String, for runID: String, in key: String) {
        chats[key]?.confirmLocalTurnAlias(confirmedID, for: runID)
        if let run = chats[key]?.run, run.id == runID || run.logicalID == runID {
            chats[key]?.run?.id = confirmedID
        } else if chats[key]?.matchesCompletedRun(runID) == true {
            chats[key]?.recordCompletedAlias(confirmedID, for: runID)
        }
        chats[key]?.recordSuccessorAlias(confirmedID, for: runID)
    }

    private func clearUnstartedRun(_ runID: String, in key: String) {
        if let run = chats[key]?.run, run.id == runID || run.logicalID == runID, run.sequence < 0 {
            chats[key]?.run = nil
        }
    }

    private func finishSend(_ key: String, version: UUID, refresh: Bool, forceReconcile: Bool = false) {
        guard connectionVersion == version else { return }
        let needsReconcile =
            forceReconcile || (chats[key]?.deferredReconcile == true)
            || (chats[key]?.sawConflictingEventDuringSend == true)
        chats[key]?.deferredReconcile = false
        chats[key]?.sawConflictingEventDuringSend = false
        chats[key]?.sending = false
        if refresh || needsReconcile { scheduleRefresh(key, reconcileRun: needsReconcile) }
    }

    private func beginRun(_ runID: String, in key: String) throws -> Bool? {
        if let existing = chats[key]?.run {
            guard existing.id == runID || existing.logicalID == runID else { throw GatewayError.rejected }
            return false
        }
        if chats[key]?.matchesCompletedRun(runID) == true { return nil }
        chats[key]?.recordSuccessorRun(runID)
        chats[key]?.run = StreamingReply(id: runID, logicalID: runID)
        return true
    }
}
