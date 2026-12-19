extension ChatTimelineBuildState {
    static func pendingInsertionIndex(
        in entries: [Entry], pending: PendingReply, candidates: Set<String>, laterRunIDs: Set<String>
    ) -> Int {
        if let anchorID = pending.anchorMessageID, !anchorID.isEmpty {
            if let anchorIdx = entries.lastIndex(where: { Self.entryContainsMessageID($0, id: anchorID) }) {
                var insertAt = anchorIdx + 1
                while insertAt < entries.count {
                    guard case .turn(let draft) = entries[insertAt], draft.pendingAnchor == anchorID else { break }
                    insertAt += 1
                }
                return insertAt
            }
        }
        let expectedKeys = Set(candidates.map { "\($0):user" })
        if let userIdx = entries.lastIndex(where: { entry in
            if case .user(let msg) = entry, let key = msg.idempotencyKey { return expectedKeys.contains(key) }
            return false
        }) {
            return userIdx + 1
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
}
