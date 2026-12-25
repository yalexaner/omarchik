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

    let localTurnIdentities: [LocalTurnIdentity]
    var entries: [Entry] = []
    private var openGroup: TurnDraft?
    private var lastUnbrokenUser: ChatMessage?

    init(localTurnIdentities: [LocalTurnIdentity] = []) {
        self.localTurnIdentities = localTurnIdentities
    }

    mutating func ingestLocalTurns(_ localTurns: [LocalUserTurn], existingMessages: [ChatMessage]) {
        for local in localTurns {
            let identity = localTurnIdentities.last { $0.draftID == local.draftID }
            let alreadyPresent = existingMessages.contains { msg in
                guard msg.role == "user" else { return false }
                if let key = msg.idempotencyKey, !key.isEmpty, local.expectedUserKeys.contains(key) { return true }
                return identity?.matchesUser(msg) == true
            }
            guard !alreadyPresent else { continue }
            let synthetic = local.syntheticMessage()
            let candidates = local.candidateRunIDs
            if let matchIdx = entries.firstIndex(where: { Self.entryMatchesRunIDs($0, candidates: candidates) }) {
                insertMatchedUser(synthetic, at: matchIdx)
            } else if let laterIdx = firstLaterLocalTurnEntryIndex(after: local.draftID) {
                entries.insert(.user(message: synthetic), at: laterIdx)
            } else {
                ingest(synthetic)
            }
        }
    }

    mutating func ingest(_ message: ChatMessage) {
        if message.role == "user" {
            flushOpenGroup()
            if let matchIdx = earlierMatchingTurnIndex(forUser: message) {
                entries.insert(.user(message: message), at: matchIdx)
            } else {
                entries.append(.user(message: message))
                lastUnbrokenUser = message
            }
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
        } else if message.isOperationalNotice {
            flushOpenGroup()
            entries.append(.standalone(message: message))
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
        } else if message.isOperationalNotice {
            if !appendNoticeToExistingTurn(message, runId: runId) {
                flushOpenGroup()
                entries.append(.standalone(message: message))
            }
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
                        runId: reply.id, logicalID: reply.logicalID, phase: reply.phase, text: reply.text,
                        activityBlocks: reply.activityBlocks, endState: reply.endState,
                        replaceRevision: reply.replaceRevision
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
                runId: reply.id, logicalID: reply.logicalID, phase: reply.phase, text: reply.text,
                activityBlocks: reply.activityBlocks, endState: reply.endState,
                replaceRevision: reply.replaceRevision
            ),
            overlayFinal: reply.finalMessage,
            pendingAnchor: pending.anchorMessageID
        )
        let allLaterRunIDs = laterRunIDs.union(pending.successorRunIDs)
        let insertionIndex = Self.pendingInsertionIndex(
            in: entries, pending: pending, candidates: candidates,
            laterRunIDs: allLaterRunIDs, localTurnIdentities: localTurnIdentities
        )
        entries.insert(.turn(overlay), at: insertionIndex)
    }

    mutating func mergeActiveRun(_ run: StreamingReply) {
        let candidates = Set([run.id, run.logicalID].filter { !$0.isEmpty })
        let live = LiveTurnState(
            runId: run.id, logicalID: run.logicalID, phase: run.phase, text: run.text,
            activityBlocks: run.activityBlocks, endState: nil,
            replaceRevision: run.replaceRevision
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
                let matchedUser = summaryUser(for: draft, precedingUsers: precedingUsers)
                return .assistantTurn(Self.buildTurn(id: ids[index], from: draft, matchedUser: matchedUser))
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
            case .user(let msg):
                if let identity = localTurnIdentities.last(where: { $0.matchesUser(msg) }) {
                    candidate = identity.userPresentationID
                } else {
                    let base = Self.messageBaseKey(for: msg)
                    let occ = (suffixCounts[base] ?? 0) + 1
                    suffixCounts[base] = occ
                    candidate = "\(base)#\(occ)"
                }
            case .standalone(let msg):
                let base = Self.messageBaseKey(for: msg)
                let occ = (suffixCounts[base] ?? 0) + 1
                suffixCounts[base] = occ
                candidate = "\(base)#\(occ)"
            case .turn(let draft):
                if let identity = matchingLocalIdentity(for: draft) {
                    candidate = identity.assistantPresentationID
                } else if let runId = draft.runId, !runId.isEmpty {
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
        if let direct = entries.lastIndex(where: { entry in
            guard case .turn(let draft) = entry else { return false }
            if let runId = draft.runId, !runId.isEmpty { return candidates.contains(runId) }
            return draft.rows.contains { $0.idempotencyKey.map { candidates.contains($0) } == true }
        }) {
            return direct
        }
        guard let nonEmptyFinalID = finalMessageID, !nonEmptyFinalID.isEmpty else { return nil }
        let idMatches = entries.indices.filter { index in
            guard case .turn(let draft) = entries[index] else { return false }
            return draft.rows.contains { $0.id == nonEmptyFinalID }
        }
        guard idMatches.count == 1, let onlyIndex = idMatches.first,
            case .turn(let matchedDraft) = entries[onlyIndex]
        else { return nil }
        if let otherRunID = matchedDraft.runId, !otherRunID.isEmpty {
            guard canInferAlias(for: candidates, to: otherRunID) else { return nil }
        } else if matchedDraft.rows.contains(where: {
            if let key = $0.idempotencyKey, !key.isEmpty { return !candidates.contains(key) }
            return false
        }) {
            return nil
        }
        return onlyIndex
    }

    func matchingLocalIdentity(for draft: TurnDraft) -> LocalTurnIdentity? {
        guard !localTurnIdentities.isEmpty else { return nil }
        var candidates: Set<String> = []
        if let runId = draft.runId, !runId.isEmpty {
            candidates.insert(runId)
        } else {
            for row in draft.rows {
                if let runId = row.runId, !runId.isEmpty {
                    candidates.insert(runId)
                } else if let key = row.idempotencyKey, !key.isEmpty {
                    candidates.insert(key)
                }
            }
        }
        guard !candidates.isEmpty else { return nil }
        return localTurnIdentities.last { $0.matchesAssistantRunIDs(candidates) }
    }

    private func matchingUser(for candidates: Set<String>) -> ChatMessage? {
        let matchedIdentities = localTurnIdentities.filter { $0.matchesAssistantRunIDs(candidates) }
        let expectedKeys = Set(candidates.map { "\($0):user" })
        for entry in entries.reversed() {
            if case .user(let msg) = entry {
                if let key = msg.idempotencyKey, expectedKeys.contains(key) { return msg }
                if matchedIdentities.contains(where: { $0.matchesUser(msg) }) { return msg }
            }
        }
        return nil
    }

    private static func closesLegacyTurn(_ message: ChatMessage) -> Bool {
        guard !message.isOperationalNotice else { return false }
        return message.isAuthoritativeTerminal(for: .final)
            || (message.role == "assistant" && (message.stopReason == "aborted" || message.stopReason == "error"))
    }

    private static func findFinalMessage(in rows: [ChatMessage]) -> Int? {
        if let stopIndex = rows.lastIndex(where: {
            $0.role == "assistant" && !$0.isOperationalNotice && $0.stopReason == "stop"
        }) {
            return stopIndex
        }
        return rows.lastIndex { row in
            !row.isOperationalNotice
                && (row.isAuthoritativeTerminal(for: .final)
                    || (row.role == "assistant" && (row.stopReason == "aborted" || row.stopReason == "error")))
        }
    }

    private static func buildTurn(id: String, from draft: TurnDraft, matchedUser: ChatMessage?) -> AssistantTurn {
        let resolved = ChatTimelineBuilder.resolveFinal(
            rows: draft.rows, historyFinal: findFinalMessage(in: draft.rows), overlayFinal: draft.overlayFinal
        )
        let steps = collectSteps(id: id, from: draft, finalIndex: resolved.finalIndex)
        let notices = collectNotices(from: draft)
        let cleanedFinal = resolved.rawFinal.map(stripWorkBlocks(from:))
        let isLive = draft.liveState?.isActive == true
        let summary =
            isLive || steps.isEmpty
            ? nil : summaryLabel(finalMessage: cleanedFinal, matchedUser: matchedUser, steps: steps)
        return AssistantTurn(
            id: id, runId: draft.runId, workSteps: steps, finalMessage: cleanedFinal,
            liveState: draft.liveState, summaryLabel: summary, notices: notices,
            finalRemoteImageMessageIDs: resolved.remoteImageMessageIDs
        )
    }

    private static func summaryLabel(
        finalMessage: ChatMessage?, matchedUser: ChatMessage?, steps: [TurnStep]
    ) -> String {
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
