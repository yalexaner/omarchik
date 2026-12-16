import Foundation

struct ChatTimelineBuildState {
    enum Entry {
        case user(message: ChatMessage)
        case turn(TurnDraft)
        case standalone(message: ChatMessage)
    }

    struct TurnDraft {
        var runId: String?
        var rows: [ChatMessage]
        var precedingUser: ChatMessage?
        var liveState: LiveTurnState?
        var overlayFinal: ChatMessage?
        var pendingAnchor: String?
    }

    private var entries: [Entry] = []
    private var openGroup: TurnDraft?
    private var lastUnbrokenUser: ChatMessage?

    mutating func ingest(_ message: ChatMessage) {
        if message.role == "user" {
            flushOpenGroup()
            entries.append(.user(message: message))
            lastUnbrokenUser = message
            return
        }
        let isAssistant = message.role == "assistant"
        let isToolOrNested =
            ["toolResult", "tool", "tool_result"].contains(message.role)
            || (message.role == "custom" && message.customType == "openclaw.nested-tool.v1")
        guard isAssistant || isToolOrNested else {
            flushOpenGroup()
            lastUnbrokenUser = nil
            entries.append(.standalone(message: message))
            return
        }
        if let runId = message.runId, !runId.isEmpty {
            ingestRunMessage(message, runId: runId)
        } else if isToolOrNested {
            ingestLegacyToolMessage(message)
        } else {
            ingestLegacyAssistantMessage(message)
        }
    }

    private mutating func ingestRunMessage(_ message: ChatMessage, runId: String) {
        if var group = openGroup, group.runId == runId {
            group.rows.append(message)
            openGroup = group
        } else {
            flushOpenGroup()
            openGroup = TurnDraft(runId: runId, rows: [message], precedingUser: lastUnbrokenUser)
            lastUnbrokenUser = nil
        }
    }

    private mutating func ingestLegacyToolMessage(_ message: ChatMessage) {
        if var group = openGroup {
            group.rows.append(message)
            openGroup = group
        } else {
            lastUnbrokenUser = nil
            entries.append(.standalone(message: message))
        }
    }

    private mutating func ingestLegacyAssistantMessage(_ message: ChatMessage) {
        if var group = openGroup, group.runId == nil {
            group.rows.append(message)
            openGroup = group
        } else {
            flushOpenGroup()
            openGroup = TurnDraft(runId: nil, rows: [message], precedingUser: lastUnbrokenUser)
            lastUnbrokenUser = nil
        }
        if Self.closesLegacyTurn(message) { flushOpenGroup() }
    }

    mutating func flushOpenGroup() {
        if let group = openGroup {
            entries.append(.turn(group))
            openGroup = nil
        }
    }

    mutating func mergePending(_ pending: PendingReply, laterRunIDs: Set<String>) {
        let reply = pending.reply
        let candidates = Set([reply.id, reply.logicalID].filter { !$0.isEmpty })
        if let index = turnIndex(matching: candidates, finalMessageID: reply.finalMessage?.id) {
            if case .turn(var draft) = entries[index] {
                let hasAuthoritative = draft.rows.contains { $0.commitsPending(reply) }
                if !hasAuthoritative {
                    if let finalMsg = reply.finalMessage, !finalMsg.content.isEmpty {
                        draft.overlayFinal = finalMsg
                    }
                    draft.liveState = LiveTurnState(
                        runId: reply.id, phase: reply.phase, text: reply.text,
                        activityBlocks: reply.activityBlocks, endState: reply.endState
                    )
                }
                entries[index] = .turn(draft)
            }
            return
        }
        let overlay = TurnDraft(
            runId: reply.id,
            rows: [],
            precedingUser: matchingUser(for: candidates),
            liveState: LiveTurnState(
                runId: reply.id, phase: reply.phase, text: reply.text,
                activityBlocks: reply.activityBlocks, endState: reply.endState
            ),
            overlayFinal: reply.finalMessage,
            pendingAnchor: pending.anchorMessageID
        )
        let allLaterRunIDs = laterRunIDs.union(pending.successorRunIDs)
        let insertionIndex = pendingInsertionIndex(
            anchorMessageID: pending.anchorMessageID, candidates: candidates, laterRunIDs: allLaterRunIDs
        )
        entries.insert(.turn(overlay), at: insertionIndex)
    }

    mutating func mergeActiveRun(_ run: StreamingReply) {
        let candidates = Set([run.id, run.logicalID].filter { !$0.isEmpty })
        let live = LiveTurnState(
            runId: run.id, phase: run.phase, text: run.text,
            activityBlocks: run.activityBlocks, endState: nil
        )
        if let index = turnIndex(matching: candidates), case .turn(var draft) = entries[index] {
            let hasPersistedFinal = draft.rows.contains { $0.commitsPending(run) }
            if !hasPersistedFinal {
                draft.liveState = live
                entries[index] = .turn(draft)
            }
            return
        }
        let draft = TurnDraft(
            runId: run.id, rows: [],
            precedingUser: matchingUser(for: candidates) ?? lastUnbrokenUser,
            liveState: live, overlayFinal: nil
        )
        entries.append(.turn(draft))
    }

    func materialize() -> [ChatTimelineItem] {
        let ids = assignStableIDs()
        var precedingUsers: [ChatMessage] = []
        return entries.enumerated().map { index, entry in
            switch entry {
            case .user(let message):
                precedingUsers.append(message)
                return .user(id: ids[index], message: message)
            case .standalone(let message):
                return .standalone(id: ids[index], message: message)
            case .turn(let draft):
                return .assistantTurn(Self.buildTurn(id: ids[index], from: draft, precedingUsers: precedingUsers))
            }
        }
    }

    private func assignStableIDs() -> [String] {
        var result = Array(repeating: "", count: entries.count)
        var suffixCounts: [String: Int] = [:]
        var usedIDs: Set<String> = []

        // Reverse suffix numbering keeps newer row IDs stable when older rows are prepended.
        for index in entries.indices.reversed() {
            let candidate: String
            switch entries[index] {
            case .user(let msg), .standalone(let msg):
                let base = Self.messageBaseKey(for: msg)
                let occ = (suffixCounts[base] ?? 0) + 1
                suffixCounts[base] = occ
                candidate = "\(base)#\(occ)"
            case .turn(let draft):
                if let runId = draft.runId, !runId.isEmpty {
                    let base = "run:\(runId)"
                    let occ = (suffixCounts[base] ?? 0) + 1
                    suffixCounts[base] = occ
                    candidate = occ == 1 ? base : "\(base)::dup-\(occ)"
                } else if let first = draft.rows.first {
                    let base = Self.messageBaseKey(for: first)
                    let occ = (suffixCounts[base] ?? 0) + 1
                    suffixCounts[base] = occ
                    candidate = "\(base)#\(occ)"
                } else {
                    let occ = (suffixCounts["turn:empty"] ?? 0) + 1
                    suffixCounts["turn:empty"] = occ
                    candidate = "turn:empty#\(occ)"
                }
            }
            var unique = candidate
            var disambiguator = 2
            while !usedIDs.insert(unique).inserted {
                unique = "\(candidate)::u\(disambiguator)"
                disambiguator += 1
            }
            result[index] = unique
        }
        return result
    }

    private static func messageBaseKey(for message: ChatMessage) -> String {
        if let id = message.id, !id.isEmpty { return "msg:\(id)" }
        let stamp = message.timestamp.map { String($0.bitPattern, radix: 16) } ?? "none"
        return "msg:anon-\(message.role)-\(stamp)"
    }

    private func turnIndex(matching candidates: Set<String>, finalMessageID: String? = nil) -> Int? {
        let nonEmptyFinalID = finalMessageID.flatMap { $0.isEmpty ? nil : $0 }
        return entries.lastIndex { entry in
            guard case .turn(let draft) = entry else { return false }
            if let runId = draft.runId, !runId.isEmpty { return candidates.contains(runId) }
            return draft.rows.contains { row in
                row.idempotencyKey.map { candidates.contains($0) } == true
                    || (nonEmptyFinalID != nil && row.id == nonEmptyFinalID)
            }
        }
    }

    private func matchingUser(for candidates: Set<String>) -> ChatMessage? {
        let expectedKeys = Set(candidates.map { "\($0):user" })
        for entry in entries.reversed() {
            if case .user(let msg) = entry, let key = msg.idempotencyKey, expectedKeys.contains(key) {
                return msg
            }
        }
        return nil
    }

    private func pendingInsertionIndex(
        anchorMessageID: String?, candidates: Set<String>, laterRunIDs: Set<String>
    ) -> Int {
        if let anchorID = anchorMessageID, !anchorID.isEmpty {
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
        if let laterIdx = entries.firstIndex(where: { entry in
            switch entry {
            case .user(let msg):
                return msg.idempotencyKey.map { laterUserKeys.contains($0) } == true
            case .turn(let draft):
                return draft.runId.map { laterRunIDs.contains($0) } == true
            case .standalone:
                return false
            }
        }) {
            return laterIdx
        }
        return entries.count
    }

    private static func entryContainsMessageID(_ entry: Entry, id: String) -> Bool {
        switch entry {
        case .user(let msg), .standalone(let msg): msg.id == id
        case .turn(let draft): draft.rows.contains { $0.id == id }
        }
    }

    private static func closesLegacyTurn(_ message: ChatMessage) -> Bool {
        message.isAuthoritativeTerminal(for: .final)
            || (message.role == "assistant" && (message.stopReason == "aborted" || message.stopReason == "error"))
    }

    private static func findFinalMessage(in rows: [ChatMessage]) -> Int? {
        if let stopIndex = rows.lastIndex(where: { $0.role == "assistant" && $0.stopReason == "stop" }) {
            return stopIndex
        }
        return rows.lastIndex { row in
            row.isAuthoritativeTerminal(for: .final)
                || (row.role == "assistant" && (row.stopReason == "aborted" || row.stopReason == "error"))
        }
    }

    private static func buildTurn(id: String, from draft: TurnDraft, precedingUsers: [ChatMessage]) -> AssistantTurn {
        let resolved = ChatTimelineBuilder.resolveFinal(
            rows: draft.rows, historyFinal: findFinalMessage(in: draft.rows), overlayFinal: draft.overlayFinal
        )
        let steps = collectSteps(id: id, from: draft, finalIndex: resolved.finalIndex)
        let cleanedFinal = resolved.rawFinal.map(stripWorkBlocks(from:))
        let isLive = draft.liveState?.isActive == true
        let summary =
            isLive || steps.isEmpty
            ? nil
            : summaryLabel(
                runId: draft.runId, finalMessage: cleanedFinal,
                precedingUser: draft.precedingUser, precedingUsers: precedingUsers, steps: steps
            )
        return AssistantTurn(
            id: id, runId: draft.runId, workSteps: steps, finalMessage: cleanedFinal,
            liveState: draft.liveState, summaryLabel: summary,
            finalRemoteImageMessageIDs: resolved.remoteImageMessageIDs
        )
    }

    private static func collectSteps(id: String, from draft: TurnDraft, finalIndex: Int?) -> [TurnStep] {
        var steps: [TurnStep] = []
        var stepSeq = 0
        func append(_ blocks: [ChatBlock], messageID: String?, includeNonFinalContent: Bool) {
            for block in blocks {
                switch block {
                case .thinking(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        stepSeq += 1
                        steps.append(.thinking(id: "\(id)-step-\(stepSeq)", text: trimmed))
                    }
                case .text(let text) where includeNonFinalContent:
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        stepSeq += 1
                        steps.append(.narration(id: "\(id)-step-\(stepSeq)", text: trimmed))
                    }
                case .tool(let kind, let callID, let name, let detail):
                    stepSeq += 1
                    steps.append(
                        .tool(id: "\(id)-step-\(stepSeq)", kind: kind, callID: callID, name: name, detail: detail))
                case .image, .remoteImage, .unavailableImage:
                    guard includeNonFinalContent else { continue }
                    stepSeq += 1
                    steps.append(.image(id: "\(id)-step-\(stepSeq)", messageID: messageID, block: block))
                default: break
                }
            }
        }
        for (index, row) in draft.rows.enumerated() {
            append(row.content, messageID: row.id, includeNonFinalContent: index != finalIndex)
        }
        if let overlayFinal = draft.overlayFinal {
            let filtered = ChatTimelineBuilder.unmatchedOverlayBlocks(from: overlayFinal.content, excluding: steps)
            append(filtered, messageID: overlayFinal.id, includeNonFinalContent: false)
        }
        if let live = draft.liveState, !live.isActive, !live.activityBlocks.isEmpty {
            let missing = ChatTimelineBuilder.unmatchedLiveActivity(from: live.activityBlocks, excluding: steps)
            append(missing, messageID: nil, includeNonFinalContent: false)
        }
        return steps
    }

    private static func stripWorkBlocks(from msg: ChatMessage) -> ChatMessage {
        let stripped = msg.content.filter { block in
            switch block {
            case .thinking, .tool: false
            default: true
            }
        }
        return ChatMessage(
            role: msg.role, id: msg.id, content: stripped,
            timestamp: msg.timestamp, idempotencyKey: msg.idempotencyKey,
            runId: msg.runId, recordTimestampMs: msg.recordTimestampMs,
            stopReason: msg.stopReason, customType: msg.customType, display: msg.display
        )
    }

    private static func summaryLabel(
        runId: String?, finalMessage: ChatMessage?,
        precedingUser: ChatMessage?, precedingUsers: [ChatMessage], steps: [TurnStep]
    ) -> String {
        let matchedUser =
            runId.flatMap { id in precedingUsers.last { $0.idempotencyKey == "\(id):user" } } ?? precedingUser
        if let endMs = finalMessage?.recordTimestampMs, let startMs = matchedUser?.timestamp {
            if let formatted = ChatTimelineBuilder.formatDuration(milliseconds: endMs - startMs) {
                return "Worked for \(formatted)"
            }
        }
        let toolCalls = steps.filter {
            if case .tool(_, .call, _, _, _) = $0 { return true }
            return false
        }.count
        if toolCalls > 0 { return toolCalls == 1 ? "Used 1 tool" : "Used \(toolCalls) tools" }
        let allTools = steps.filter {
            if case .tool = $0 { return true }
            return false
        }.count
        if allTools > 0 { return allTools == 1 ? "Used 1 tool" : "Used \(allTools) tools" }
        let onlyThinking = steps.allSatisfy {
            if case .thinking = $0 { return true }
            return false
        }
        if onlyThinking { return "Thought" }
        return steps.count == 1 ? "1 step" : "\(steps.count) steps"
    }
}
