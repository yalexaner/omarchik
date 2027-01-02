import Foundation

enum SendOutcome: Equatable, Sendable {
    case accepted
    case ambiguous(String)
    case staleConnection
}

struct LocalSendIntent: Equatable, Sendable {
    let sessionKey: String
    let attemptID: UUID
    let draftID: String
    let userPresentationID: String
}

struct LocalTurnIdentity: Equatable, Sendable {
    let draftID: String
    let userPresentationID: String
    let assistantPresentationID: String
    var aliases: Set<String>
    var userKeys: Set<String>
    var observedUserMessageID: String?
    var isConfirmed: Bool

    init(draftID: String) {
        self.draftID = draftID
        userPresentationID = "local:\(draftID):user"
        assistantPresentationID = "local:\(draftID):assistant"
        aliases = [draftID]
        userKeys = ["\(draftID):user"]
        isConfirmed = false
    }

    mutating func recordAlias(_ alias: String) {
        guard !alias.isEmpty else { return }
        aliases.insert(alias)
        userKeys.insert("\(alias):user")
    }

    func matchesUser(_ message: ChatMessage) -> Bool {
        guard message.role == "user" else { return false }
        if message.id == userPresentationID { return true }
        if let key = message.idempotencyKey, !key.isEmpty, userKeys.contains(key) { return true }
        if let observedUserMessageID, !observedUserMessageID.isEmpty, message.id == observedUserMessageID {
            return true
        }
        return false
    }

    func matchesAssistantRunIDs(_ candidates: Set<String>) -> Bool {
        !aliases.isDisjoint(with: candidates)
    }
}

struct LocalUserTurn: Equatable, Sendable {
    enum DeliveryState: Equatable, Sendable {
        case sending
        case accepted
        case ambiguous
    }

    let draftID: String
    let attemptID: UUID
    let presentationID: String
    let assistantPresentationID: String
    let text: String
    let draftImages: [DraftImage]
    let createdAtMs: Double
    var confirmedRunID: String?
    var state: DeliveryState = .sending
    var unmatchedAuthoritativeTails = 0

    var imagePreviews: [Data] { draftImages.map(\.data) }

    init(
        draftID: String, attemptID: UUID = UUID(), text: String, draftImages: [DraftImage],
        createdAtMs: Double = Date().timeIntervalSince1970 * 1_000
    ) {
        self.draftID = draftID
        self.attemptID = attemptID
        presentationID = "local:\(draftID):user"
        assistantPresentationID = "local:\(draftID):assistant"
        self.text = text
        self.draftImages = draftImages
        self.createdAtMs = createdAtMs
    }

    init(
        draftID: String, attemptID: UUID = UUID(), text: String, imagePreviews: [Data],
        createdAtMs: Double = Date().timeIntervalSince1970 * 1_000
    ) {
        self.init(
            draftID: draftID, attemptID: attemptID, text: text,
            draftImages: imagePreviews.map { DraftImage(data: $0, origin: .file) },
            createdAtMs: createdAtMs
        )
    }

    var candidateRunIDs: Set<String> {
        var ids: Set<String> = [draftID]
        if let confirmedRunID, !confirmedRunID.isEmpty { ids.insert(confirmedRunID) }
        return ids
    }

    var expectedUserKeys: Set<String> {
        Set(candidateRunIDs.map { "\($0):user" })
    }

    func syntheticMessage() -> ChatMessage {
        var blocks: [ChatBlock] = imagePreviews.map { .image($0) }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(.text(text))
        }
        return ChatMessage(
            role: "user",
            id: presentationID,
            content: blocks,
            timestamp: createdAtMs,
            idempotencyKey: "\(draftID):user"
        )
    }
}

extension Chat {
    static let maxLocalTurns = 8
    static let maxLocalTurnIdentities = 32

    mutating func upsertLocalTurn(_ turn: LocalUserTurn) {
        if let idx = localTurns.firstIndex(where: { $0.draftID == turn.draftID }) {
            localTurns[idx] = turn
        } else {
            localTurns.append(turn)
            if localTurns.count > Self.maxLocalTurns {
                localTurns.removeFirst(localTurns.count - Self.maxLocalTurns)
            }
        }
        if !localTurnIdentities.contains(where: { $0.draftID == turn.draftID }) {
            localTurnIdentities.append(LocalTurnIdentity(draftID: turn.draftID))
            if localTurnIdentities.count > Self.maxLocalTurnIdentities {
                localTurnIdentities.removeFirst(localTurnIdentities.count - Self.maxLocalTurnIdentities)
            }
        }
    }

    mutating func confirmLocalTurnAlias(_ confirmedID: String, for draftID: String) {
        if let idx = localTurns.firstIndex(where: { $0.draftID == draftID }) {
            localTurns[idx].confirmedRunID = confirmedID
        }
        if let idx = localTurnIdentities.firstIndex(where: { $0.draftID == draftID }) {
            localTurnIdentities[idx].recordAlias(confirmedID)
            localTurnIdentities[idx].isConfirmed = true
        }
    }

    mutating func setLocalTurnState(_ state: LocalUserTurn.DeliveryState, for draftID: String) {
        if let idx = localTurns.firstIndex(where: { $0.draftID == draftID }) {
            localTurns[idx].state = state
        }
    }

    mutating func removeLocalTurn(draftID: String) {
        localTurns.removeAll { $0.draftID == draftID }
    }

    mutating func restoreAmbiguousLocalTurn(_ prior: LocalUserTurn, replacingAttempt attemptID: UUID) {
        guard
            let idx = localTurns.firstIndex(where: {
                $0.draftID == prior.draftID && $0.attemptID == attemptID && $0.state == .sending
            })
        else { return }
        var restored = prior
        if restored.confirmedRunID == nil, let learnedRunID = localTurns[idx].confirmedRunID {
            restored.confirmedRunID = learnedRunID
        }
        if matchesCompletedRun(prior.draftID) || hasProvenTerminal(for: prior.draftID) {
            markCompleted(id: prior.draftID)
            restored.state = .accepted
            localTurns[idx] = restored
            reconcileLocalTurns(authoritativeTail: false, inFlightRunID: nil)
            return
        }
        localTurns[idx] = restored
    }

    mutating func applyCachedBaseline(_ cached: CachedTranscript) {
        messages = cached.messages
        if (cached.schemaVersion ?? 1) < CachedTranscript.currentSchemaVersion || cached.forceReplaceWindow == true {
            deltaCursor = nil
            olderPage = nil
            forceReplaceWindow = true
        } else {
            deltaCursor = cached.deltaCursor
            olderPage = cached.olderPage
        }
        hasBaseline = true
        hasCompletedInitialLoad = true
        reconcileFinishedReplies()
        reconcileLocalTurns(authoritativeTail: false, inFlightRunID: nil)
    }

    mutating func resolvePendingAliasesFromHistory() {
        guard !finishedReplies.isEmpty else { return }
        let pendingFinalIDCounts = Dictionary(
            grouping: finishedReplies.compactMap { pending -> String? in
                guard let id = pending.reply.finalMessage?.id, !id.isEmpty else { return nil }
                return id
            },
            by: { $0 }
        ).mapValues(\.count)
        for index in finishedReplies.indices {
            let reply = finishedReplies[index].reply
            guard reply.id == reply.logicalID,
                let finalID = reply.finalMessage?.id, !finalID.isEmpty,
                pendingFinalIDCounts[finalID] == 1
            else { continue }
            let draftID = reply.logicalID
            guard hasUnresolvedLocalAlias(for: draftID) else { continue }
            let idMatches = messages.filter { $0.id == finalID }
            guard idMatches.count == 1, let matched = idMatches.first, matched.commitsPending(reply),
                let serverRunID = matched.runId, !serverRunID.isEmpty, serverRunID != draftID
            else { continue }
            if hasContradictoryRunEvidence(for: draftID, serverRunID: serverRunID, excludingPendingAt: index) {
                continue
            }
            confirmLocalTurnAlias(serverRunID, for: draftID)
            markCompleted(id: serverRunID, logicalID: draftID)
            recordSuccessorAlias(serverRunID, for: draftID)
            finishedReplies[index].reply.id = serverRunID
        }
    }

    private func hasUnresolvedLocalAlias(for draftID: String) -> Bool {
        guard let identity = localTurnIdentities.last(where: { $0.draftID == draftID }),
            !identity.isConfirmed,
            identity.aliases == [draftID]
        else { return false }
        if let local = localTurns.last(where: { $0.draftID == draftID }), local.confirmedRunID != nil {
            return false
        }
        return true
    }

    private func hasContradictoryRunEvidence(
        for draftID: String, serverRunID: String, excludingPendingAt index: Int
    ) -> Bool {
        if let live = run, live.id == serverRunID || live.logicalID == serverRunID { return true }
        if matchesCompletedRun(serverRunID) || matchesInferredEndedRun(serverRunID) { return true }
        let otherPending = finishedReplies.enumerated().contains { offset, other in
            offset != index && (other.reply.id == serverRunID || other.reply.logicalID == serverRunID)
        }
        if otherPending { return true }
        let otherIdentity = localTurnIdentities.contains {
            $0.matchesAssistantRunIDs([serverRunID]) && $0.draftID != draftID
        }
        if otherIdentity { return true }
        let draftUserKey = "\(draftID):user"
        return messages.contains { msg in
            msg.runId == draftID || msg.idempotencyKey == draftID || msg.idempotencyKey == draftUserKey
        }
    }

    static func isTerminalAssistant(_ message: ChatMessage, allowLegacyUnstopped: Bool = false) -> Bool {
        guard message.role == "assistant", !message.isOperationalNotice else { return false }
        if message.stopReason == "aborted" || message.stopReason == "error" { return true }
        if message.stopReason == nil {
            return allowLegacyUnstopped && message.isAuthoritativeTerminal(for: .final)
        }
        return message.isAuthoritativeTerminal(for: .final)
    }

    func candidateRunIDs(for runID: String) -> Set<String> {
        var candidates: Set<String> = [runID]
        if let local = localTurns.last(where: { $0.draftID == runID || $0.confirmedRunID == runID }) {
            candidates.formUnion(local.candidateRunIDs)
        }
        if let identity = localTurnIdentities.last(where: { $0.draftID == runID || $0.aliases.contains(runID) }) {
            candidates.formUnion(identity.aliases)
        }
        return candidates
    }

    func hasProvenTerminal(for runID: String) -> Bool {
        let candidates = candidateRunIDs(for: runID)
        return messages.contains { msg in
            guard Self.isTerminalAssistant(msg) else { return false }
            if let rid = msg.runId, !rid.isEmpty { return candidates.contains(rid) }
            return msg.idempotencyKey.map { candidates.contains($0) } == true
        }
    }

    mutating func recordCompletedProvenTerminals(
        for runIDs: Set<String>, inFlightRunID: String?,
        allowLegacyUnstopped: Bool = true, legacyTailMessages: [ChatMessage]? = nil
    ) {
        guard !runIDs.isEmpty else { return }
        for runID in runIDs {
            let candidates = candidateRunIDs(for: runID)
            if let inFlightRunID, candidates.contains(inFlightRunID) { continue }
            if let live = run, candidates.contains(live.id) || candidates.contains(live.logicalID) { continue }
            guard
                let terminal = messages.last(where: { msg in
                    let allowLegacy = allowLegacyUnstopped && (legacyTailMessages?.contains(msg) ?? true)
                    guard Self.isTerminalAssistant(msg, allowLegacyUnstopped: allowLegacy) else {
                        return false
                    }
                    if let rid = msg.runId, !rid.isEmpty { return candidates.contains(rid) }
                    return msg.idempotencyKey.map { candidates.contains($0) } == true
                })
            else { continue }
            for candidate in candidates { markCompleted(id: candidate) }
            if let rid = terminal.runId, !rid.isEmpty { markCompleted(id: rid, logicalID: runID) }
        }
    }

    mutating func reconcileLocalTurns(
        authoritativeTail: Bool, completeAuthoritativeTail: Bool = false, inFlightRunID: String?,
        ambiguousAttemptsAtRequest: Set<UUID> = [], legacyTailMessages: [ChatMessage]? = nil
    ) {
        let ambiguousIDs = Set(
            localTurns
                .filter { $0.state == .ambiguous || ambiguousAttemptsAtRequest.contains($0.attemptID) }
                .flatMap(\.candidateRunIDs)
        )
        if authoritativeTail || inFlightRunID != nil {
            recordCompletedProvenTerminals(
                for: ambiguousIDs, inFlightRunID: inFlightRunID,
                allowLegacyUnstopped: authoritativeTail, legacyTailMessages: legacyTailMessages
            )
        }
        var surviving: [LocalUserTurn] = []
        for var local in localTurns {
            let candidates = local.candidateRunIDs
            let idIndex = localTurnIdentities.firstIndex { $0.draftID == local.draftID }
            if let userIdx = matchedUserMessageIndex(for: local, identityIndex: idIndex) {
                recordObservedUser(messages[userIdx], identityIndex: idIndex)
                removeRestorableDraft(runID: local.draftID)
                continue
            }
            let runActive = isRunActive(candidates: candidates, inFlightRunID: inFlightRunID)
            if authoritativeTail, local.state != .sending, !runActive {
                if messages.contains(where: { matchesAssistant($0, candidates: candidates) }) {
                    // Retain overlay until keyed user echo arrives, with bounded expiry for keyless servers.
                    local.unmatchedAuthoritativeTails += 1
                    if local.unmatchedAuthoritativeTails >= 3 { continue }
                } else if local.state == .ambiguous, ambiguousAttemptsAtRequest.contains(local.attemptID) {
                    enqueueRetiredAmbiguousTurn(local, completeAuthoritativeTail: completeAuthoritativeTail)
                    continue
                }
            }
            surviving.append(local)
        }
        localTurns = surviving
        retireDeliveredRestorableDrafts(inFlightRunID: inFlightRunID)
    }

    private func matchedUserMessageIndex(for local: LocalUserTurn, identityIndex: Int?) -> Int? {
        messages.lastIndex { msg in
            guard msg.role == "user" else { return false }
            if let key = msg.idempotencyKey, !key.isEmpty, local.expectedUserKeys.contains(key) { return true }
            if let identityIndex, localTurnIdentities[identityIndex].matchesUser(msg) { return true }
            return false
        }
    }

    func isRunActive(candidates: Set<String>, inFlightRunID: String?) -> Bool {
        inFlightRunID.map { candidates.contains($0) } == true
            || run.map { candidates.contains($0.id) || candidates.contains($0.logicalID) } == true
            || finishedReplies.contains {
                candidates.contains($0.reply.id) || candidates.contains($0.reply.logicalID)
            }
    }

    func matchesAmbiguousEvidence(
        _ message: ChatMessage, candidateRunIDs: Set<String>, expectedUserKeys: Set<String>
    ) -> Bool {
        if message.role == "user", let key = message.idempotencyKey, !key.isEmpty {
            return expectedUserKeys.contains(key)
        }
        return matchesAssistant(message, candidates: candidateRunIDs)
    }

    private mutating func recordObservedUser(_ message: ChatMessage, identityIndex: Int?) {
        guard let identityIndex else { return }
        if let id = message.id, !id.isEmpty { localTurnIdentities[identityIndex].observedUserMessageID = id }
        if let key = message.idempotencyKey, !key.isEmpty { localTurnIdentities[identityIndex].userKeys.insert(key) }
    }

    func matchesAssistant(_ message: ChatMessage, candidates: Set<String>) -> Bool {
        guard message.role == "assistant" else { return false }
        if let rid = message.runId, !rid.isEmpty { return candidates.contains(rid) }
        return message.idempotencyKey.map { candidates.contains($0) } == true
    }
}
