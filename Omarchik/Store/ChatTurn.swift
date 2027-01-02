import Foundation

enum ChatTimelineItem: Identifiable, Equatable, Sendable {
    case user(id: String, message: ChatMessage)
    case assistantTurn(AssistantTurn)
    case standalone(id: String, message: ChatMessage)

    var id: String {
        switch self {
        case .user(let id, _), .standalone(let id, _): id
        case .assistantTurn(let turn): turn.id
        }
    }
}

enum TurnStep: Identifiable, Equatable, Sendable {
    case thinking(id: String, text: String)
    case narration(id: String, text: String)
    case tool(id: String, kind: ToolBlockKind, callID: String?, name: String, detail: String?)
    case images(id: String, messageID: String?, blocks: [ChatBlock])

    var id: String {
        switch self {
        case .thinking(let id, _), .narration(let id, _),
            .tool(let id, _, _, _, _), .images(let id, _, _):
            id
        }
    }
}

struct LiveRetainedStep: Equatable, Sendable {
    static let maxSteps = 16
    static let maxUTF8Bytes = 16_384

    enum Kind: Equatable, Sendable {
        case thinking
        case narration
    }

    let kind: Kind
    let text: String

    static func append(
        kind: Kind, rawText: String, to steps: inout [LiveRetainedStep], utf8Bytes: inout Int
    ) {
        let bounded = boundedText(rawText, maxUTF8Bytes: maxUTF8Bytes)
        guard !bounded.isEmpty else { return }
        let entry = LiveRetainedStep(kind: kind, text: bounded)
        guard steps.last != entry else { return }
        let byteCount = bounded.utf8.count
        while !steps.isEmpty, steps.count >= maxSteps || utf8Bytes + byteCount > maxUTF8Bytes {
            utf8Bytes -= steps.removeFirst().text.utf8.count
        }
        steps.append(entry)
        utf8Bytes += byteCount
    }

    static func hasVisibleThinking(in activityBlocks: [ChatBlock]) -> Bool {
        activityBlocks.contains { block in
            if case .thinking = block { return block.isVisible }
            return false
        }
    }

    static func recordCleared(
        thinkingFrom activityBlocks: [ChatBlock], narration: String?, thinkingAfterNarration: Bool = false,
        to steps: inout [LiveRetainedStep], utf8Bytes: inout Int
    ) {
        if thinkingAfterNarration, let narration, !narration.isEmpty {
            append(kind: .narration, rawText: narration, to: &steps, utf8Bytes: &utf8Bytes)
        }
        for case .thinking(let thought) in activityBlocks {
            append(kind: .thinking, rawText: thought, to: &steps, utf8Bytes: &utf8Bytes)
        }
        if !thinkingAfterNarration, let narration, !narration.isEmpty {
            append(kind: .narration, rawText: narration, to: &steps, utf8Bytes: &utf8Bytes)
        }
    }

    static func removeTrailingNarration(
        matching rawText: String, from steps: inout [LiveRetainedStep], utf8Bytes: inout Int
    ) {
        let bounded = boundedText(rawText, maxUTF8Bytes: maxUTF8Bytes)
        guard !bounded.isEmpty else { return }
        var index = steps.endIndex - 1
        while index >= steps.startIndex, steps[index].kind == .thinking {
            index -= 1
        }
        guard index >= steps.startIndex, steps[index].kind == .narration, steps[index].text == bounded else { return }
        utf8Bytes -= steps.remove(at: index).text.utf8.count
    }

    private static func boundedText(_ raw: String, maxUTF8Bytes: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count > maxUTF8Bytes else { return trimmed }
        var end = trimmed.startIndex
        var bytes = 0
        for character in trimmed {
            let size = String(character).utf8.count
            if bytes + size > maxUTF8Bytes { break }
            bytes += size
            end = trimmed.index(after: end)
        }
        return String(trimmed[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct LiveTurnState: Equatable, Sendable {
    let runId: String
    let logicalID: String
    let phase: String
    let text: String
    let activityBlocks: [ChatBlock]
    let endState: ChatEvent.State?
    let replaceRevision: Int
    let stepRevision: Int
    let clearedPreambles: [String]
    let hasPendingClearedStep: Bool
    let liveRetainedSteps: [LiveRetainedStep]

    init(
        runId: String,
        logicalID: String? = nil,
        phase: String,
        text: String,
        activityBlocks: [ChatBlock],
        endState: ChatEvent.State?,
        replaceRevision: Int = 0,
        stepRevision: Int = 0,
        clearedPreambles: [String] = [],
        hasPendingClearedStep: Bool = false,
        liveRetainedSteps: [LiveRetainedStep] = []
    ) {
        self.runId = runId
        self.logicalID = logicalID ?? runId
        self.phase = phase
        self.text = text
        self.activityBlocks = activityBlocks
        self.endState = endState
        self.replaceRevision = replaceRevision
        self.stepRevision = stepRevision
        self.clearedPreambles = clearedPreambles
        self.hasPendingClearedStep = hasPendingClearedStep
        self.liveRetainedSteps = liveRetainedSteps
    }

    var isActive: Bool { endState == nil }
}

struct AssistantTurn: Identifiable, Equatable, Sendable {
    let id: String
    let runId: String?
    let workSteps: [TurnStep]
    let finalMessage: ChatMessage?
    let liveState: LiveTurnState?
    let summaryLabel: String?
    var notices: [ChatMessage] = []
    var finalRemoteImageMessageIDs: [String: String?] = [:]

    func messageID(forRemoteImage source: String) -> String? {
        if let mapped = finalRemoteImageMessageIDs[source] { return mapped }
        return finalMessage?.id
    }
}

enum ChatTimelineBuilder {
    static let maxDurationMilliseconds: Double = 365 * 86_400 * 1_000

    static func build(
        messages: [ChatMessage],
        activeRun: StreamingReply? = nil,
        finishedReplies: [PendingReply] = [],
        localTurns: [LocalUserTurn] = [],
        localTurnIdentities: [LocalTurnIdentity] = [],
        allowPendingProjection: Bool = true
    ) -> [ChatTimelineItem] {
        let visible = Chat.visible(messages)
        var state = ChatTimelineBuildState(localTurnIdentities: localTurnIdentities)
        for message in visible {
            state.ingest(message)
        }
        state.flushOpenGroup()
        state.ingestLocalTurns(localTurns, existingMessages: visible)

        let unreconciled = finishedReplies.filter { pending in
            !isCommitted(pending, in: visible)
        }
        for (index, pending) in unreconciled.enumerated() {
            var laterRunIDs: Set<String> = []
            for later in unreconciled.dropFirst(index + 1) {
                laterRunIDs.insert(later.reply.id)
                laterRunIDs.insert(later.reply.logicalID)
            }
            if let activeRun {
                laterRunIDs.insert(activeRun.id)
                laterRunIDs.insert(activeRun.logicalID)
            }
            state.mergePending(pending, laterRunIDs: laterRunIDs, allowProjection: allowPendingProjection)
        }
        if let activeRun {
            state.mergeActiveRun(activeRun)
        }
        return state.materialize()
    }

    static func formatDuration(milliseconds: Double) -> String? {
        guard milliseconds.isFinite, milliseconds >= 0, milliseconds <= maxDurationMilliseconds else { return nil }
        let totalSeconds = Int((milliseconds / 1_000).rounded())
        if totalSeconds < 60 { return "\(totalSeconds)s" }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return seconds == 0 ? "\(minutes)m" : "\(minutes)m \(seconds)s"
    }

    static func unmatchedLiveActivity(from blocks: [ChatBlock], excluding steps: [TurnStep]) -> [ChatBlock] {
        var seenToolIDs: Set<String> = []
        var seenThinking: Set<String> = []
        for step in steps {
            switch step {
            case .tool(_, let kind, let callID?, _, _) where !callID.isEmpty:
                seenToolIDs.insert("\(kind.rawValue):\(callID)")
            case .thinking(_, let text):
                seenThinking.insert(text)
            default: break
            }
        }
        return blocks.filter { block in
            switch block {
            case .tool(let kind, let callID?, _, _) where !callID.isEmpty:
                return seenToolIDs.insert("\(kind.rawValue):\(callID)").inserted
            case .thinking(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && seenThinking.insert(trimmed).inserted
            default:
                return true
            }
        }
    }

    static func unmatchedOverlayBlocks(from blocks: [ChatBlock], excluding steps: [TurnStep]) -> [ChatBlock] {
        var seenToolIDs: Set<String> = []
        for step in steps {
            if case .tool(_, let kind, let callID?, _, _) = step, !callID.isEmpty {
                seenToolIDs.insert("\(kind.rawValue):\(callID)")
            }
        }
        return blocks.filter { block in
            if case .tool(let kind, let callID?, _, _) = block, !callID.isEmpty {
                return seenToolIDs.insert("\(kind.rawValue):\(callID)").inserted
            }
            return true
        }
    }

    struct ResolvedFinal {
        let finalIndex: Int?
        let rawFinal: ChatMessage?
        let remoteImageMessageIDs: [String: String?]
    }

    static func resolveFinal(
        rows: [ChatMessage], historyFinal: Int?, overlayFinal: ChatMessage?
    ) -> ResolvedFinal {
        let overlayFinal = overlayFinal?.isOperationalNotice == true ? nil : overlayFinal
        if let overlay = overlayFinal, let idx = historyFinal {
            let row = rows[idx]
            let historyImages = row.visibleImageBlocks
            let missingImages = !overlay.visibleImageBlocks.allSatisfy { historyImages.contains($0) }
            let needsMerge =
                (!row.hasVisibleProse && row.hasVisibleProseOrImage) || (row.hasVisibleProse && missingImages)
            if needsMerge {
                let merged = mergeOverlayFinal(overlay, into: row)
                return ResolvedFinal(
                    finalIndex: idx, rawFinal: merged.message, remoteImageMessageIDs: merged.remoteImageMessageIDs
                )
            }
        }
        if let overlay = overlayFinal {
            return ResolvedFinal(finalIndex: nil, rawFinal: overlay, remoteImageMessageIDs: [:])
        }
        return ResolvedFinal(
            finalIndex: historyFinal, rawFinal: historyFinal.map { rows[$0] }, remoteImageMessageIDs: [:])
    }

    static func mergeOverlayFinal(
        _ overlay: ChatMessage, into historyRow: ChatMessage
    ) -> (message: ChatMessage, remoteImageMessageIDs: [String: String?]) {
        var merged = historyRow.content
        var remoteImageMessageIDs: [String: String?] = [:]
        let keepOverlayProse = !historyRow.hasVisibleProse
        for block in overlay.content {
            switch block {
            case .thinking, .tool, .unknown:
                continue
            case .text:
                if keepOverlayProse { merged.append(block) }
            case .image, .unavailableImage:
                if !merged.contains(block) { merged.append(block) }
            case .remoteImage(let source):
                if !merged.contains(block) {
                    merged.append(block)
                    remoteImageMessageIDs.updateValue(overlay.id, forKey: source)
                }
            }
        }
        let message = ChatMessage(
            role: historyRow.role, id: historyRow.id, content: merged,
            timestamp: historyRow.timestamp ?? overlay.timestamp,
            idempotencyKey: historyRow.idempotencyKey ?? overlay.idempotencyKey,
            runId: historyRow.runId ?? overlay.runId,
            recordTimestampMs: historyRow.recordTimestampMs ?? overlay.recordTimestampMs,
            stopReason: historyRow.stopReason ?? overlay.stopReason,
            customType: historyRow.customType ?? overlay.customType,
            display: historyRow.display ?? overlay.display,
            provider: historyRow.provider ?? overlay.provider,
            model: historyRow.model ?? overlay.model,
            deliveryMirror: historyRow.deliveryMirror ?? overlay.deliveryMirror
        )
        return (message, remoteImageMessageIDs)
    }

    private static func isCommitted(_ pending: PendingReply, in messages: [ChatMessage]) -> Bool {
        let reply = pending.reply
        let candidates = Set([reply.id, reply.logicalID].filter { !$0.isEmpty })
        return messages.contains { message in
            guard message.commitsPending(reply) else { return false }
            if let msgRunID = message.runId, !msgRunID.isEmpty {
                return candidates.contains(msgRunID)
            }
            if let key = message.idempotencyKey, !key.isEmpty {
                return candidates.contains(key)
            }
            if let finalID = reply.finalMessage?.id, !finalID.isEmpty, message.id == finalID { return true }
            return false
        }
    }
}
