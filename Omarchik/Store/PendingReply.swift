struct PendingReply: Equatable {
    var reply: StreamingReply
    var anchorMessageID: String?
    var refreshedAfterTerminal = false
    static let maxSuccessorRunIDs = 64
    var successorRunIDs: [String] = []
    var priorHistoryTime: Double?
    private(set) var retainedPriorMessageID: String?
    private(set) var lostSuccessorIDs = false

    mutating func recordSuccessor(_ id: String, aliasOf original: String? = nil) {
        guard !id.isEmpty, !successorRunIDs.contains(id) else { return }
        if let original {
            guard let index = successorRunIDs.firstIndex(of: original) else { return }
            successorRunIDs.insert(id, at: index + 1)
        } else {
            successorRunIDs.append(id)
        }
        // Keep early and recent anchors, and remember that a gap can contain later runs.
        if successorRunIDs.count > Self.maxSuccessorRunIDs {
            successorRunIDs.remove(at: Self.maxSuccessorRunIDs / 2)
            lostSuccessorIDs = true
        }
    }

    mutating func retainPriorBoundary(in page: [ChatMessage], replacing previous: [ChatMessage]) {
        let retained = retainedPriorMessageID
        retainedPriorMessageID = nil
        let original = anchorMessageID.flatMap { $0.isEmpty ? nil : $0 }
        if let original, page.contains(where: { $0.id == original }) { return }
        let originalIndex = original.flatMap { anchor in previous.lastIndex { $0.id == anchor } }
        let retainedIndex = retained.flatMap { anchor in previous.lastIndex { $0.id == anchor } }
        guard let index = originalIndex ?? retainedIndex else { return }
        let previousCounts = Dictionary(grouping: previous.compactMap(\.id), by: { $0 })
        let priorIDs = Set(previous[...index].compactMap(\.id).filter { previousCounts[$0]?.count == 1 })
        let pageCounts = Dictionary(grouping: page.compactMap(\.id), by: { $0 })
        retainedPriorMessageID =
            page.last { row in
                guard let id = row.id, !id.isEmpty, pageCounts[id]?.count == 1 else { return false }
                return priorIDs.contains(id)
            }?.id
    }

    static func historyTime(of message: ChatMessage) -> Double? {
        if let recorded = message.recordTimestampMs, recorded.isFinite { return recorded }
        if let timestamp = message.timestamp, timestamp.isFinite { return timestamp }
        return nil
    }
}
