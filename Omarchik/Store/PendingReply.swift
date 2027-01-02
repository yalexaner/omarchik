import Foundation

struct StreamingReply: Equatable {
    static let maxClearedPreambles = 16
    static let maxClearedPreamblesUTF8Bytes = 16_384

    var id: String
    var logicalID: String
    var phase = ""
    var text = ""
    var sequence = -1
    var finalMessage: ChatMessage?
    var endState: ChatEvent.State?
    var sessionAbortable = false
    var hasDelta = false
    var activityBlocks: [ChatBlock] = []
    var sawReplaceInLinkEpoch: Int?
    var replaceRevision = 0
    var stepRevision = 0
    var clearedPreambles: [String] = []
    var clearedPreamblesUTF8Bytes = 0
    var preambleProjectionOverflowed = false
    var confirmedAggregatePrefixUTF8: Int?
    var pendingClearedStep: String?
    var liveRetainedSteps: [LiveRetainedStep] = []
    var liveRetainedUTF8Bytes = 0
    var thinkingUpdatedAfterNarration = false

    init(id: String, logicalID: String? = nil) {
        self.id = id
        self.logicalID = logicalID ?? id
    }

    var isTerminal: Bool { endState != nil }

    var projectedLiveText: String {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        guard !preambleProjectionOverflowed,
            let offset = confirmedAggregatePrefixUTF8,
            offset > 0, offset <= text.utf8.count
        else { return text }
        let utf8Index = text.utf8.index(text.utf8.startIndex, offsetBy: offset)
        guard let scalarIndex = utf8Index.samePosition(in: text) else { return text }
        return String(text[scalarIndex...])
    }

    func liveTurnState(allowProjection: Bool = true, activeOnly: Bool = false) -> LiveTurnState {
        let carriedPreambles = !activeOnly && allowProjection && !preambleProjectionOverflowed ? clearedPreambles : []
        let retainedSteps = activeOnly && allowProjection && !preambleProjectionOverflowed ? liveRetainedSteps : []
        return LiveTurnState(
            runId: id, logicalID: logicalID, phase: phase, text: allowProjection ? projectedLiveText : text,
            activityBlocks: activityBlocks, endState: activeOnly ? nil : endState, replaceRevision: replaceRevision,
            stepRevision: stepRevision, clearedPreambles: carriedPreambles,
            hasPendingClearedStep: pendingClearedStep != nil, liveRetainedSteps: retainedSteps
        )
    }

    mutating func replaceReconciledText(_ updated: String) {
        guard updated != text else { return }
        let previousText = text
        let previousVisible = projectedLiveText
        if let pending = pendingClearedStep {
            let trimmedPending = pending.trimmingCharacters(in: .whitespacesAndNewlines)
            let corroborated =
                !preambleProjectionOverflowed && !trimmedPending.isEmpty
                && PreambleProjection.hasTrailingContent(in: updated, after: clearedPreambles + [trimmedPending])
            if corroborated {
                graduatePendingClearedStepIfNeeded()
            } else {
                pendingClearedStep = nil
                LiveRetainedStep.removeTrailingNarration(
                    matching: trimmedPending, from: &liveRetainedSteps, utf8Bytes: &liveRetainedUTF8Bytes)
            }
        }
        text = updated
        let extendsPrevious = !previousText.isEmpty && updated.utf8.starts(with: previousText.utf8)
        if let offset = confirmedAggregatePrefixUTF8, extendsPrevious {
            confirmedAggregatePrefixUTF8 = offset
        } else if !preambleProjectionOverflowed, !clearedPreambles.isEmpty {
            confirmedAggregatePrefixUTF8 = PreambleProjection.confirmedAggregatePrefixUTF8(
                in: updated, preambles: clearedPreambles, previousVisible: previousVisible
            )
        } else {
            confirmedAggregatePrefixUTF8 = nil
        }
    }

    mutating func apply(_ event: ChatEvent, linkEpoch: Int = 0) {
        sequence = event.seq
        switch event.state {
        case .status:
            if let phase = event.phase { self.phase = phase }
        case .delta:
            hasDelta = true
            let delta = event.deltaText ?? ""
            let hasVisibleDelta = !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if event.replace == true {
                applyReplaceDelta(delta, linkEpoch: linkEpoch)
            } else if !delta.isEmpty {
                if hasVisibleDelta {
                    graduatePendingClearedStepIfNeeded()
                    thinkingUpdatedAfterNarration = false
                }
                text += delta
            }
            if let message = event.message { applyActivity(from: message, hasDeltaText: hasVisibleDelta) }
        case .final, .aborted, .error:
            finalMessage = event.message
            endState = event.state
        }
    }

    private mutating func applyActivity(from message: ChatMessage, hasDeltaText: Bool) {
        let activity = message.content.filter { block in
            switch block {
            case .thinking, .tool: true
            default: false
            }
        }
        guard !activity.isEmpty else { return }
        if activity.contains(where: \.isVisible) { graduatePendingClearedStepIfNeeded() }
        if !hasDeltaText, LiveRetainedStep.hasVisibleThinking(in: activity) { thinkingUpdatedAfterNarration = true }
        activityBlocks = activity
    }

    private mutating func applyReplaceDelta(_ delta: String, linkEpoch: Int) {
        let previousVisible = projectedLiveText
        let trimmedOld = previousVisible.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEmptyClear = delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        LiveRetainedStep.recordCleared(
            thinkingFrom: activityBlocks, narration: isEmptyClear ? trimmedOld : nil,
            thinkingAfterNarration: thinkingUpdatedAfterNarration,
            to: &liveRetainedSteps, utf8Bytes: &liveRetainedUTF8Bytes)
        if isEmptyClear {
            confirmedAggregatePrefixUTF8 = nil
            if !trimmedOld.isEmpty { pendingClearedStep = previousVisible }
        } else {
            graduatePendingClearedStepIfNeeded()
            if !preambleProjectionOverflowed, !clearedPreambles.isEmpty {
                confirmedAggregatePrefixUTF8 = PreambleProjection.confirmedAggregatePrefixUTF8(
                    in: delta, preambles: clearedPreambles, previousVisible: previousVisible
                )
            } else {
                confirmedAggregatePrefixUTF8 = nil
            }
        }
        text = delta
        sawReplaceInLinkEpoch = linkEpoch
        replaceRevision += 1
        activityBlocks.removeAll()
        thinkingUpdatedAfterNarration = false
    }

    private mutating func graduatePendingClearedStepIfNeeded() {
        guard let pending = pendingClearedStep else { return }
        pendingClearedStep = nil
        let trimmed = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stepRevision += 1
        recordClearedPreamble(trimmed)
    }

    private mutating func recordClearedPreamble(_ preamble: String) {
        guard !preambleProjectionOverflowed else { return }
        let byteCount = preamble.utf8.count
        let exceedsCount = clearedPreambles.count >= Self.maxClearedPreambles
        let exceedsBytes = clearedPreamblesUTF8Bytes + byteCount > Self.maxClearedPreamblesUTF8Bytes
        if exceedsCount || exceedsBytes {
            preambleProjectionOverflowed = true
            clearedPreambles.removeAll()
            clearedPreamblesUTF8Bytes = 0
            return
        }
        clearedPreambles.append(preamble)
        clearedPreamblesUTF8Bytes += byteCount
    }
}

struct PendingReply: Equatable {
    var reply: StreamingReply
    var anchorMessageID: String?
    var refreshedAfterTerminal = false
    static let maxSuccessorRunIDs = 64
    var successorRunIDs: [String] = []
    var priorHistoryTime: Double?
    private(set) var retainedPriorMessageID: String?
    private(set) var lostSuccessorIDs = false

    func projectedFinalMessage(allowProjection: Bool) -> ChatMessage? {
        guard let finalMessage = reply.finalMessage else { return nil }
        guard allowProjection, !refreshedAfterTerminal, !finalMessage.isOperationalNotice else {
            return finalMessage
        }
        let lastVisibleStep =
            reply.projectedLiveText.isEmpty ? (reply.pendingClearedStep ?? "") : reply.projectedLiveText
        return PreambleProjection.projectFinalMessage(
            finalMessage,
            clearedPreambles: reply.clearedPreambles,
            overflowed: reply.preambleProjectionOverflowed,
            lastVisibleStep: lastVisibleStep
        )
    }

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

enum PreambleProjection {
    static func hasTrailingContent(in text: String, after preambles: [String]) -> Bool {
        guard !preambles.isEmpty, let remainderStart = matchPreamblesPrefix(in: text, preambles: preambles)
        else { return false }
        return !text[remainderStart...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func confirmedAggregatePrefixUTF8(
        in text: String, preambles: [String], previousVisible: String
    ) -> Int? {
        let trimmedPrev = previousVisible.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preambles.isEmpty, !trimmedPrev.isEmpty,
            let remainderStart = matchPreamblesPrefix(in: text, preambles: preambles)
        else { return nil }
        let remainderTrimmed = text[remainderStart...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainderTrimmed.isEmpty, remainderTrimmed.hasPrefix(trimmedPrev) else { return nil }
        return text.utf8.distance(from: text.startIndex, to: remainderStart)
    }

    static func projectFinalMessage(
        _ message: ChatMessage, clearedPreambles: [String], overflowed: Bool, lastVisibleStep: String
    ) -> ChatMessage {
        let trimmedStep = lastVisibleStep.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !overflowed, !clearedPreambles.isEmpty, !trimmedStep.isEmpty,
            let projectedBlocks = stripLeadingPreambles(from: message.content, preambles: clearedPreambles)
        else { return message }
        let survivingProse = projectedBlocks.compactMap { block -> String? in
            guard case .text(let value) = block else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard !survivingProse.isEmpty else { return message }
        let matchesStep =
            survivingProse.joined(separator: "\n\n").hasPrefix(trimmedStep)
            || survivingProse.joined(separator: "\n").hasPrefix(trimmedStep)
        guard matchesStep else { return message }
        return message.replacingContent(projectedBlocks)
    }

    static func unshownPreambles(_ preambles: [String], in terminalBlocks: [ChatBlock]) -> [String] {
        guard !preambles.isEmpty, !terminalBlocks.isEmpty else { return preambles }
        var remainingBlocks = terminalBlocks
        var unshown: [String] = []
        for preamble in preambles {
            if let stripped = stripLeadingPreambles(from: remainingBlocks, preambles: [preamble]) {
                remainingBlocks = stripped
            } else {
                unshown.append(preamble)
            }
        }
        return unshown
    }

    private static func stripLeadingPreambles(from blocks: [ChatBlock], preambles: [String]) -> [ChatBlock]? {
        var result: [ChatBlock] = []
        result.reserveCapacity(blocks.count)
        var preambleIndex = 0
        var blockIndex = 0
        while blockIndex < blocks.count, preambleIndex < preambles.count {
            let block = blocks[blockIndex]
            blockIndex += 1
            guard case .text(let text) = block else {
                result.append(block)
                continue
            }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            guard let consumed = consumePreamblesFromTextBlock(text, preambles: preambles, startIndex: preambleIndex)
            else { return nil }
            preambleIndex = consumed.nextPreambleIndex
            if let remainder = consumed.remainder {
                result.append(.text(remainder))
            }
        }
        guard preambleIndex == preambles.count else { return nil }
        if blockIndex < blocks.count {
            result.append(contentsOf: blocks[blockIndex...])
        }
        return result
    }

    private static func matchPreamblesPrefix(in text: String, preambles: [String]) -> String.Index? {
        var cursor = skipLeadingWhitespace(in: text, from: text.startIndex)
        for (offset, preamble) in preambles.enumerated() {
            guard text[cursor...].hasPrefix(preamble) else { return nil }
            cursor = text.index(cursor, offsetBy: preamble.count)
            let isLast = offset == preambles.count - 1
            guard let next = advancePastLineBoundary(in: text, from: cursor, skipNextLineIndent: !isLast) else {
                return nil
            }
            cursor = next
        }
        return cursor < text.endIndex ? cursor : nil
    }

    private static func consumePreamblesFromTextBlock(
        _ text: String, preambles: [String], startIndex: Int
    ) -> (nextPreambleIndex: Int, remainder: String?)? {
        var cursor = skipLeadingWhitespace(in: text, from: text.startIndex)
        var preambleIndex = startIndex
        while preambleIndex < preambles.count {
            let preamble = preambles[preambleIndex]
            guard text[cursor...].hasPrefix(preamble) else { return nil }
            cursor = text.index(cursor, offsetBy: preamble.count)
            preambleIndex += 1
            if text[cursor...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (preambleIndex, nil)
            }
            let skipIndent = preambleIndex < preambles.count
            guard let next = advancePastLineBoundary(in: text, from: cursor, skipNextLineIndent: skipIndent) else {
                return nil
            }
            cursor = next
            if preambleIndex == preambles.count {
                return (preambleIndex, String(text[cursor...]))
            }
        }
        return (preambleIndex, nil)
    }

    private static func advancePastLineBoundary(
        in text: String, from index: String.Index, skipNextLineIndent: Bool
    ) -> String.Index? {
        var cursor = skipHorizontalSpaces(in: text, from: index)
        guard cursor < text.endIndex, isLineBreak(text[cursor]) else { return nil }
        cursor = text.index(after: cursor)
        while cursor < text.endIndex {
            let lineScan = skipHorizontalSpaces(in: text, from: cursor)
            if lineScan < text.endIndex, isLineBreak(text[lineScan]) {
                cursor = text.index(after: lineScan)
                continue
            }
            return skipNextLineIndent ? lineScan : cursor
        }
        return cursor
    }

    private static func skipLeadingWhitespace(in text: String, from index: String.Index) -> String.Index {
        var cursor = index
        while cursor < text.endIndex, text[cursor].isWhitespace {
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    private static func skipHorizontalSpaces(in text: String, from index: String.Index) -> String.Index {
        var cursor = index
        while cursor < text.endIndex, text[cursor] == " " || text[cursor] == "\t" {
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    private static func isLineBreak(_ character: Character) -> Bool {
        character == "\n" || character == "\r" || character == "\r\n"
    }
}
