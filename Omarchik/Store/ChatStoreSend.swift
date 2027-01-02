import Foundation

extension ChatStore {
    func admitInconclusiveRecoveryRetry(draftID: UUID, to key: String) -> SendAdmission {
        guard var current = chats[key] else { return .alreadyDelivered }
        current.retireDeliveredRestorableDrafts(inFlightRunID: current.run?.id)
        chats[key] = current
        guard
            let queued = current.restorableDrafts.first(where: {
                $0.draftID == draftID && $0.kind == .inconclusiveAmbiguous
            })
        else { return .alreadyDelivered }
        let runID = queued.draftID.uuidString
        guard !current.hasObservedDeliveryEvidence(for: runID, inFlightRunID: current.run?.id) else {
            current.removeRestorableDraft(draftID: queued.draftID)
            chats[key] = current
            return .alreadyDelivered
        }
        return admitSend(
            text: queued.text, images: queued.images, id: queued.draftID, to: key,
            recoveryKind: .inconclusiveAmbiguous
        )
    }

    func admitSend(
        text: String, images: [DraftImage], id: UUID, to key: String,
        recoveryKind: RestorableDraft.Kind = .unsent
    ) -> SendAdmission {
        guard connectionState == .connected, !isProbing else { return .rejected(GatewayError.disconnected) }
        var chat = chat(key)
        guard chat.run == nil, !chat.sending else { return .rejected(GatewayError.rejected) }
        let hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty
        guard hasContent, images.count <= Self.maximumDraftImages else { return .rejected(GatewayError.rejected) }
        let runID = id.uuidString
        if chat.matchesCompletedRun(runID) || chat.hasProvenTerminal(for: runID) {
            chat.markCompleted(id: runID)
            chat.setLocalTurnState(.accepted, for: runID)
            chat.removeRestorableDraft(draftID: id)
            chat.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: nil)
            chat.error = nil
            chats[key] = chat
            return .alreadyDelivered
        }
        if chat.hasObservedDeliveryEvidence(for: runID, inFlightRunID: chat.run?.id) {
            chat.setLocalTurnState(.accepted, for: runID)
            chat.removeRestorableDraft(draftID: id)
            chat.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: chat.run?.id)
            chat.error = nil
            chats[key] = chat
            return .alreadyDelivered
        }
        let existingKind = chat.restorableDrafts.first { $0.draftID == id }?.kind
        let effectiveKind: RestorableDraft.Kind =
            existingKind == .inconclusiveAmbiguous ? .inconclusiveAmbiguous : recoveryKind
        chat.removeRestorableDraft(draftID: id)
        let priorAmbiguous = chat.localTurns.last { $0.draftID == runID && $0.state == .ambiguous }
        let attempt = AdmittedSend(
            key: key, draftID: id, runID: runID, attemptID: UUID(),
            version: connectionVersion, text: text, images: images,
            priorAmbiguous: priorAmbiguous, recoveryKind: effectiveKind
        )
        stageLocalSend(attempt, into: &chat)
        return .admitted(attempt)
    }

    @discardableResult
    func send(text: String, images: [DraftImage], id: UUID, to key: String) async throws -> SendOutcome {
        switch admitSend(text: text, images: images, id: id, to: key) {
        case .alreadyDelivered:
            return .accepted
        case .rejected(let error):
            throw error
        case .admitted(let attempt):
            return try await executeAdmittedSend(attempt)
        }
    }

    @discardableResult
    func executeAdmittedSend(_ attempt: AdmittedSend) async throws -> SendOutcome {
        var sendFinished = false
        defer { if !sendFinished { finishSend(attempt.key, version: attempt.version, refresh: false) } }

        let attachments: [ChatAttachment]
        do {
            attachments = try await encodeAttachmentsOrRollback(attempt: attempt)
        } catch {
            if connectionVersion != attempt.version {
                cancelLocalSendIntent(attemptID: attempt.attemptID)
                return .staleConnection
            }
            throw error
        }
        guard connectionVersion == attempt.version else {
            cancelLocalSendIntent(attemptID: attempt.attemptID)
            return .staleConnection
        }
        guard connectionState == .connected, !isProbing else {
            rollbackLocalSend(attempt, error: GatewayError.disconnected)
            throw GatewayError.disconnected
        }

        let outcome = try await dispatchSend(attempt, attachments: attachments)
        sendFinished = true
        if outcome != .staleConnection {
            let forceReconcile: Bool
            if case .ambiguous = outcome { forceReconcile = true } else { forceReconcile = false }
            finishSend(attempt.key, version: attempt.version, refresh: true, forceReconcile: forceReconcile)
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

    private func stageLocalSend(_ attempt: AdmittedSend, into chat: inout Chat) {
        let localTurn = LocalUserTurn(
            draftID: attempt.runID, attemptID: attempt.attemptID,
            text: attempt.text, draftImages: attempt.images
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
        _ attempt: AdmittedSend, attachments: [ChatAttachment]
    ) async throws -> SendOutcome {
        if var current = chats[attempt.key] {
            if current.hasObservedDeliveryEvidence(for: attempt.runID, inFlightRunID: current.run?.id) {
                current.setLocalTurnState(.accepted, for: attempt.runID)
                current.removeRestorableDraft(draftID: attempt.draftID)
                current.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: current.run?.id)
                current.error = nil
                chats[attempt.key] = current
                cancelLocalSendIntent(attemptID: attempt.attemptID)
                return .accepted
            }
        }
        let createdRun: Bool?
        do {
            createdRun = try beginRun(attempt.runID, in: attempt.key)
        } catch {
            rollbackLocalSend(attempt, error: error)
            throw error
        }
        guard let createdRun else {
            let activeRunID = chats[attempt.key]?.run?.id
            chats[attempt.key]?.setLocalTurnState(.accepted, for: attempt.runID)
            chats[attempt.key]?.removeRestorableDraft(draftID: attempt.draftID)
            chats[attempt.key]?.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: activeRunID)
            return .accepted
        }
        do {
            let response = try await gateway.sendTracked(
                OutgoingMessage(id: attempt.draftID, text: attempt.text, attachments: attachments), to: attempt.key
            )
            guard connectionVersion == attempt.version else {
                cancelLocalSendIntent(attemptID: attempt.attemptID)
                return .staleConnection
            }
            chats[attempt.key]?.setLocalTurnState(.accepted, for: attempt.runID)
            chats[attempt.key]?.removeRestorableDraft(draftID: attempt.draftID)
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
        _ error: any Error, attempt: AdmittedSend, createdRun: Bool
    ) throws -> SendOutcome {
        guard connectionVersion == attempt.version else {
            cancelLocalSendIntent(attemptID: attempt.attemptID)
            return .staleConnection
        }
        if createdRun { clearUnstartedRun(attempt.runID, in: attempt.key) }
        if let dispatchError = error as? ChatSendDispatchError {
            if dispatchError.dispatched {
                chats[attempt.key]?.setLocalTurnState(.ambiguous, for: attempt.runID)
                chats[attempt.key]?.error = dispatchError.underlying.localizedDescription
                return .ambiguous(dispatchError.underlying.localizedDescription)
            }
            rollbackLocalSend(attempt, error: dispatchError.underlying)
            throw dispatchError.underlying
        }
        rollbackLocalSend(attempt, error: error)
        throw error
    }

    private func encodeAttachmentsOrRollback(attempt: AdmittedSend) async throws -> [ChatAttachment] {
        let policy = self.policy
        let diagnostics = self.diagnostics
        let images = attempt.images
        let text = attempt.text
        do {
            let attachments = try await Task.detached(priority: .userInitiated) {
                try ImageAttachments.encode(images, message: text, policy: policy, diagnostics: diagnostics)
            }.value
            try Task.checkCancellation()
            return attachments
        } catch {
            rollbackLocalSend(attempt, error: error)
            throw error
        }
    }

    private func rollbackLocalSend(_ attempt: AdmittedSend, error: any Error) {
        cancelLocalSendIntent(attemptID: attempt.attemptID)
        guard connectionVersion == attempt.version, var current = chats[attempt.key] else { return }
        if let prior = attempt.priorAmbiguous {
            current.restoreAmbiguousLocalTurn(prior, replacingAttempt: attempt.attemptID)
            if current.hasObservedDeliveryEvidence(for: attempt.runID) {
                current.removeRestorableDraft(draftID: attempt.draftID)
                current.error = nil
            } else {
                current.error = error.localizedDescription
            }
            chats[attempt.key] = current
            return
        }
        if current.hasObservedDeliveryEvidence(for: attempt.runID) {
            current.setLocalTurnState(.accepted, for: attempt.runID)
            current.removeRestorableDraft(draftID: attempt.draftID)
            current.reconcileLocalTurns(authoritativeTail: false, inFlightRunID: current.run?.id)
            current.error = nil
            chats[attempt.key] = current
            return
        }
        current.removeLocalTurn(draftID: attempt.runID)
        current.error = error.localizedDescription
        current.enqueueRestorableDraft(
            RestorableDraft(
                draftID: attempt.draftID, text: attempt.text, images: attempt.images,
                kind: attempt.recoveryKind, errorMessage: error.localizedDescription
            )
        )
        chats[attempt.key] = current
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
