extension ChatTimelineBuildState {
    static func pendingInsertionIndex(
        in entries: [Entry], pending: PendingReply, candidates: Set<String>,
        laterRunIDs: Set<String>, localTurnIdentities: [LocalTurnIdentity] = []
    ) -> Int {
        if let userIdx = matchingUserIndex(
            in: entries, candidates: candidates, localTurnIdentities: localTurnIdentities
        ) {
            let lowerBound = userIdx + 1
            let promptEnd =
                entries[lowerBound...].firstIndex { entry in
                    switch entry {
                    case .user: true
                    case .turn(let draft): draft.runId.map { laterRunIDs.contains($0) } == true
                    case .standalone: false
                    }
                } ?? entries.endIndex
            if let anchored = anchorInsertionIndex(
                in: entries, range: userIdx..<promptEnd, anchorID: pending.anchorMessageID
            ) {
                return max(lowerBound, anchored)
            }
            return lowerBound
        }
        if let anchorInsertion = anchorInsertionIndex(
            in: entries, range: entries.startIndex..<entries.endIndex, anchorID: pending.anchorMessageID
        ) {
            return anchorInsertion
        }
        let laterUserKeys = Set(laterRunIDs.map { "\($0):user" })
        let firstKnownSuccessor =
            entries.firstIndex { entry in
                switch entry {
                case .user(let msg):
                    return msg.idempotencyKey.map { laterUserKeys.contains($0) } == true
                case .turn(let draft):
                    return draft.runId.map { laterRunIDs.contains($0) } == true
                case .standalone:
                    return false
                }
            } ?? entries.endIndex
        guard pending.lostSuccessorIDs else { return firstKnownSuccessor }

        // An unmatched entry before the first retained successor can itself be an evicted successor.
        // Leave proven prior history in place, then insert before the unclassified tail.
        let prior = entries[..<firstKnownSuccessor].lastIndex { Self.precedes(pending, entry: $0) }
        return prior.map { $0 + 1 } ?? entries.startIndex
    }

    private static func matchingUserIndex(
        in entries: [Entry], candidates: Set<String>, localTurnIdentities: [LocalTurnIdentity]
    ) -> Int? {
        let matchedIdentities = localTurnIdentities.filter { $0.matchesAssistantRunIDs(candidates) }
        var expectedKeys = Set(candidates.map { "\($0):user" })
        for identity in matchedIdentities { expectedKeys.formUnion(identity.userKeys) }
        return entries.lastIndex { entry in
            guard case .user(let msg) = entry else { return false }
            if let key = msg.idempotencyKey, expectedKeys.contains(key) { return true }
            return matchedIdentities.contains { $0.matchesUser(msg) }
        }
    }

    private static func anchorInsertionIndex(
        in entries: [Entry], range: Range<Int>, anchorID: String?
    ) -> Int? {
        guard let anchorID, !anchorID.isEmpty,
            let anchorIdx = entries[range].lastIndex(where: { Self.entryContainsMessageID($0, id: anchorID) })
        else { return nil }
        var insertAt = anchorIdx + 1
        while insertAt < range.upperBound {
            guard case .turn(let draft) = entries[insertAt], draft.pendingAnchor == anchorID else { break }
            insertAt += 1
        }
        return insertAt
    }

    private static func precedes(_ pending: PendingReply, entry: Entry) -> Bool {
        if let id = pending.retainedPriorMessageID, entryContainsMessageID(entry, id: id) { return true }
        let time: Double?
        switch entry {
        case .user(let row), .standalone(let row):
            time = PendingReply.historyTime(of: row)
        case .turn(let draft):
            // Pending replies are merged oldest first.
            if draft.rows.isEmpty, draft.liveState != nil { return true }
            time = draft.rows.compactMap(PendingReply.historyTime(of:)).max()
        }
        if let time, let boundary = pending.priorHistoryTime { return time < boundary }
        return false
    }

    private static func entryContainsMessageID(_ entry: Entry, id: String) -> Bool {
        switch entry {
        case .user(let msg), .standalone(let msg): msg.id == id
        case .turn(let draft): draft.rows.contains { $0.id == id }
        }
    }

    func firstLaterLocalTurnEntryIndex(after draftID: String) -> Int? {
        guard let idx = localTurnIdentities.lastIndex(where: { $0.draftID == draftID }),
            idx + 1 < localTurnIdentities.count
        else { return nil }
        let laterIdentities = Array(localTurnIdentities[(idx + 1)...])
        let laterAliases = Set(laterIdentities.flatMap(\.aliases))
        return entries.firstIndex { entry in
            switch entry {
            case .user(let msg):
                return laterIdentities.contains { $0.matchesUser(msg) }
            case .turn:
                return Self.entryMatchesRunIDs(entry, candidates: laterAliases)
            case .standalone:
                return false
            }
        }
    }

    func earlierMatchingTurnIndex(forUser message: ChatMessage) -> Int? {
        guard let identity = localTurnIdentities.last(where: { $0.matchesUser(message) }) else { return nil }
        if let matchIdx = entries.firstIndex(where: { Self.entryMatchesRunIDs($0, candidates: identity.aliases) }) {
            return matchIdx
        }
        return firstLaterLocalTurnEntryIndex(after: identity.draftID)
    }

    mutating func insertMatchedUser(_ user: ChatMessage, at index: Int) {
        if case .turn(var draft) = entries[index] {
            draft.precedingUser = user
            entries[index] = .turn(draft)
        }
        entries.insert(.user(message: user), at: index)
    }

    func summaryUser(for draft: TurnDraft, precedingUsers: [ChatMessage]) -> ChatMessage? {
        if let runId = draft.runId, !runId.isEmpty {
            if let exact = precedingUsers.last(where: { $0.idempotencyKey == "\(runId):user" }) { return exact }
        }
        if let identity = matchingLocalIdentity(for: draft) {
            if let aliased = precedingUsers.last(where: { identity.matchesUser($0) }) { return aliased }
        }
        return draft.precedingUser
    }

    static func entryMatchesRunIDs(_ entry: Entry, candidates: Set<String>) -> Bool {
        guard case .turn(let draft) = entry else { return false }
        if let runId = draft.runId, !runId.isEmpty { return candidates.contains(runId) }
        return draft.rows.contains { row in
            if let rid = row.runId, !rid.isEmpty { return candidates.contains(rid) }
            return row.idempotencyKey.map { candidates.contains($0) } == true
        }
    }

    func canInferAlias(for candidates: Set<String>, to otherRunID: String) -> Bool {
        guard candidates.count == 1, let draftID = candidates.first,
            let identity = localTurnIdentities.last(where: { $0.draftID == draftID }),
            !identity.isConfirmed,
            identity.aliases == [draftID]
        else { return false }
        let ownedByOther = localTurnIdentities.contains {
            $0.matchesAssistantRunIDs([otherRunID]) && $0.draftID != draftID
        }
        if ownedByOther { return false }
        let draftUserKey = "\(draftID):user"
        return !entries.contains { entry in
            switch entry {
            case .user(let msg):
                msg.id != identity.userPresentationID
                    && (msg.idempotencyKey == draftUserKey || identity.matchesUser(msg))
            case .turn(let draft):
                draft.runId == draftID
                    || draft.rows.contains { $0.runId == draftID || $0.idempotencyKey == draftID }
            case .standalone:
                false
            }
        }
    }
}
