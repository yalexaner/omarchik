import Foundation

enum ConnectionBannerState: Equatable, Sendable {
    case hidden
    case reconnecting
    case offline(String)
}

struct RefreshIntent: Equatable, Sendable {
    var reconcileRun = false
    var includeSessions = false

    mutating func merge(_ other: Self) {
        reconcileRun = reconcileRun || other.reconcileRun
        includeSessions = includeSessions || other.includeSessions
    }
}

struct RefreshTask {
    let id: UUID
    let task: Task<Void, Never>
}

struct Chat {
    static let maxCompletedRunIDs = 32
    static let maxFinishedReplies = 8

    var messages: [ChatMessage] = []
    var localTurns: [LocalUserTurn] = []
    var localTurnIdentities: [LocalTurnIdentity] = []
    var run: StreamingReply?
    var finishedReplies: [PendingReply] = []
    var completedRunIDs: [String] = []
    var inferredEndedRuns: [InferredEndedRun] = []
    var olderPage: HistoryPage?
    var deltaCursor: String?
    var forceReplaceWindow = false
    var hasBaseline = false
    var hasCompletedInitialLoad = false
    var provisionalMessageIDs: Set<String> = []
    var historyRequest: UUID?
    var loading = false
    var sending = false
    var stopping = false
    var error: String?
    var abortError: String?
    var abortErrorRunID: String?
    var historyError: String?
    var activeAbortError: String? {
        guard let abortError, let run, let runID = abortErrorRunID,
            run.id == runID || run.logicalID == runID
        else { return nil }
        return abortError
    }
    var displayedError: String? { error ?? activeAbortError ?? historyError }
    var deferredReconcile = false
    var sawConflictingEventDuringSend = false
    var reconnectFollowUpLinkEpoch: Int?

    func matchesCompletedRun(_ id: String) -> Bool {
        completedRunIDs.contains(id)
    }

    mutating func markCompleted(id: String, logicalID: String? = nil) {
        appendCompletedID(id)
        if let logicalID, logicalID != id {
            appendCompletedID(logicalID)
        }
    }

    mutating func recordCompletedAlias(_ alias: String, for runID: String) {
        appendCompletedID(alias)
        for index in finishedReplies.indices {
            let reply = finishedReplies[index].reply
            if reply.id == runID || reply.logicalID == runID {
                finishedReplies[index].reply.id = alias
            }
        }
        reconcileFinishedReplies()
    }

    mutating func recordSuccessorRun(_ runID: String) {
        for index in finishedReplies.indices {
            finishedReplies[index].recordSuccessor(runID)
        }
    }

    mutating func recordSuccessorAlias(_ confirmedID: String, for runID: String) {
        for index in finishedReplies.indices {
            finishedReplies[index].recordSuccessor(confirmedID, aliasOf: runID)
        }
    }

    mutating func recordFinishedReply(_ stream: StreamingReply) {
        if stream.endState == .error, stream.finalMessage == nil, stream.text.isEmpty {
            return
        }
        let priorTime = messages.reversed().lazy.compactMap(PendingReply.historyTime(of:)).first
        finishedReplies.append(
            PendingReply(reply: stream, anchorMessageID: messages.last?.id, priorHistoryTime: priorTime)
        )
        reconcileFinishedReplies()
        if finishedReplies.count > Self.maxFinishedReplies {
            finishedReplies.removeFirst(finishedReplies.count - Self.maxFinishedReplies)
        }
    }

    mutating func reconcileRun(_ active: ChatHistory.ActiveRun?, inferredAbsence: Bool = false) {
        if let active {
            if matchesCompletedRun(active.runId) || matchesInferredEndedRun(active.runId) {
                if let current = run, current.id == active.runId || current.logicalID == active.runId {
                    run = nil
                }
                return
            }
            var stream: StreamingReply
            if let existing = run, existing.id == active.runId || existing.logicalID == active.runId {
                stream = existing
            } else {
                stream = StreamingReply(id: active.runId)
            }
            let extendsExisting =
                stream.text.isEmpty
                || (active.text.count > stream.text.count
                    && (active.text.hasPrefix(stream.text) || active.text.hasSuffix(stream.text)))
            if extendsExisting { stream.text = active.text }
            stream.sessionAbortable = active.sessionAbortable == true
            run = stream
        } else if let current = run {
            if inferredAbsence {
                markInferredEnded(id: current.id, logicalID: current.logicalID, sequence: current.sequence)
            } else {
                markCompleted(id: current.id, logicalID: current.logicalID)
            }
            run = nil
        }
    }

    mutating func replaceTail(with page: [ChatMessage], from history: ChatHistory) {
        let previous = finishedReplies.isEmpty ? [] : messages
        let shouldReplace = forceReplaceWindow || history.windowReset == true
        let overlap = shouldReplace ? nil : unambiguousOverlapIndex(for: page)
        if let overlap {
            let pageIDs = Set(page.compactMap(\.id))
            let prefix = messages.prefix(upTo: overlap).filter { msg in
                guard let id = msg.id else { return true }
                return !(provisionalMessageIDs.contains(id) && pageIDs.contains(id))
            }
            messages = prefix + page
            if overlap == 0 { olderPage = history.olderPage() }
        } else {
            messages = page
            olderPage = history.olderPage()
        }
        for index in finishedReplies.indices {
            finishedReplies[index].retainPriorBoundary(in: messages, replacing: previous)
        }
        provisionalMessageIDs.removeAll()
        forceReplaceWindow = false
    }

    private func unambiguousOverlapIndex(for page: [ChatMessage]) -> Int? {
        guard let first = page.first, let firstID = first.id else { return nil }
        let idMatches = messages.indices.filter { messages[$0].id == firstID }
        if idMatches.count == 1 { return idMatches[0] }
        guard idMatches.count > 1 else { return nil }
        let exactMatches = idMatches.filter { messages[$0] == first }
        return exactMatches.count == 1 ? exactMatches[0] : nil
    }

    mutating func prepend(_ history: ChatHistory, after request: HistoryPage) {
        let older = Self.visible(history.messages ?? [])
        var existing = messages
        var toPrepend: [ChatMessage] = []
        for message in older {
            if let id = message.id {
                let idMatches = existing.filter { $0.id == id }
                if idMatches.count == 1, older.filter({ $0.id == id }).count == 1, idMatches[0] == message {
                    continue
                }
                if idMatches.contains(message) { continue }
            }
            toPrepend.append(message)
        }
        existing.insert(contentsOf: toPrepend, at: 0)
        messages = existing
        let next = history.olderPage(after: request)
        olderPage = next == request ? nil : next
        reconcileFinishedReplies()
        reconcileLocalTurns(authoritativeTail: false, inFlightRunID: nil)
    }

    mutating func applyProvisionalTailTerminals(_ terminals: [ChatMessage]) {
        let nonProvisionalIDs = Set(
            messages.compactMap(\.id).filter { !$0.isEmpty && !provisionalMessageIDs.contains($0) }
        )
        applyDelta(terminals, consumeProvisional: false)
        for msg in terminals where msg.isVisibleInTranscript {
            if let id = msg.id, !id.isEmpty, !nonProvisionalIDs.contains(id) {
                provisionalMessageIDs.insert(id)
            }
        }
    }

    mutating func applyDelta(_ rawDelta: [ChatMessage], consumeProvisional: Bool = true) {
        let incoming = Dictionary(grouping: rawDelta) { $0.id }
        if consumeProvisional, !provisionalMessageIDs.isEmpty {
            let counts = Dictionary(grouping: messages.indices) { messages[$0].id }
            let toDrop = Set(
                provisionalMessageIDs.filter { id in
                    incoming[id]?.count == 1 && counts[id]?.count == 1
                })
            if !toDrop.isEmpty {
                messages.removeAll { msg in msg.id.map { toDrop.contains($0) } == true }
                provisionalMessageIDs.subtract(toDrop)
            }
        }
        let loaded = Dictionary(grouping: messages.indices) { messages[$0].id }
        var toRemove: Set<Int> = []
        for message in rawDelta {
            if !message.isVisibleInTranscript {
                if let id = message.id, !id.isEmpty, incoming[id]?.count == 1 {
                    if let matches = loaded[id], matches.count == 1, let index = matches.first {
                        toRemove.insert(index)
                    }
                }
                continue
            }
            guard let id = message.id, !id.isEmpty, let matches = loaded[id] else {
                messages.append(message)
                continue
            }
            if matches.count == 1, incoming[id]?.count == 1, let index = matches.first {
                messages[index] = message
            } else if !matches.contains(where: { messages[$0] == message }) {
                messages.append(message)
            }
        }
        if !toRemove.isEmpty {
            messages = messages.enumerated().compactMap { toRemove.contains($0.offset) ? nil : $0.element }
        }
    }

    mutating func applyHistory(
        _ history: ChatHistory, finishedIDsAtRequest: Set<String> = [],
        ambiguousAttemptsAtRequest: Set<UUID> = [], inFlightRunID: String? = nil
    ) {
        let raw = history.messages ?? []
        if history.kind == "delta", !forceReplaceWindow, history.windowReset != true {
            applyDelta(raw)
        } else {
            replaceTail(with: Self.visible(raw), from: history)
        }
        deltaCursor = history.deltaCursor
        hasBaseline = true
        hasCompletedInitialLoad = true
        let activeRunID = inFlightRunID ?? history.inFlightRun?.runId
        reconcileFinishedReplies(
            inFlightRunID: activeRunID,
            markRefreshedIDs: finishedIDsAtRequest,
            authoritativeAbsence: history.kind != "delta" || activeRunID != nil
        )
        reconcileLocalTurns(
            authoritativeTail: history.kind != "delta",
            inFlightRunID: activeRunID,
            ambiguousAttemptsAtRequest: ambiguousAttemptsAtRequest
        )
    }

    mutating func reconcileFinishedReplies(
        inFlightRunID: String? = nil,
        markRefreshedIDs: Set<String> = [],
        authoritativeAbsence: Bool = false
    ) {
        resolvePendingAliasesFromHistory()
        if !markRefreshedIDs.isEmpty {
            for index in finishedReplies.indices {
                let reply = finishedReplies[index].reply
                if markRefreshedIDs.contains(reply.id) || markRefreshedIDs.contains(reply.logicalID) {
                    finishedReplies[index].refreshedAfterTerminal = true
                }
            }
        }
        let currentMessages = messages
        finishedReplies.removeAll { pending in
            if Self.isCommitted(pending, in: currentMessages) { return true }
            let reply = pending.reply
            let isEmptyAborted = reply.endState == .aborted && reply.finalMessage == nil && reply.text.isEmpty
            let coveredByRefresh =
                markRefreshedIDs.contains(reply.id) || markRefreshedIDs.contains(reply.logicalID)
            if authoritativeAbsence, isEmptyAborted, pending.refreshedAfterTerminal, coveredByRefresh {
                return inFlightRunID != reply.id && inFlightRunID != reply.logicalID
            }
            return false
        }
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
            if let finalID = reply.finalMessage?.id, !finalID.isEmpty, message.id == finalID {
                return true
            }
            return false
        }
    }

    private mutating func appendCompletedID(_ id: String) {
        guard !id.isEmpty else { return }
        if let existing = completedRunIDs.firstIndex(of: id) {
            completedRunIDs.remove(at: existing)
        }
        completedRunIDs.append(id)
        if completedRunIDs.count > Self.maxCompletedRunIDs {
            completedRunIDs.removeFirst(completedRunIDs.count - Self.maxCompletedRunIDs)
        }
    }

    static func visible(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter(\.isVisibleInTranscript)
    }
}

extension ChatHistory {
    func olderPage(after request: HistoryPage = .tail) -> HistoryPage? {
        if let olderCursor, !olderCursor.isEmpty { return .older(olderCursor) }
        guard hasMore == true else { return nil }
        let offset: Int
        switch request {
        case .tail: offset = 0
        case .offset(let value): offset = value
        case .older, .delta: return nil
        }
        if let nextOffset { return nextOffset > offset ? .offset(nextOffset) : nil }
        let (fallback, overflow) = offset.addingReportingOverflow((messages ?? []).count)
        return !overflow && fallback > offset ? .offset(fallback) : nil
    }
}

struct StreamingReply: Equatable {
    var id: String
    var logicalID: String
    var phase = "starting_model"
    var text = ""
    var sequence = -1
    var finalMessage: ChatMessage?
    var endState: ChatEvent.State?
    var sessionAbortable = false
    var hasDelta = false
    var activityBlocks: [ChatBlock] = []
    var sawReplaceInLinkEpoch: Int?
    var replaceRevision = 0

    init(id: String, logicalID: String? = nil) {
        self.id = id
        self.logicalID = logicalID ?? id
    }

    var isTerminal: Bool { endState != nil }

    mutating func apply(_ event: ChatEvent, linkEpoch: Int = 0) {
        sequence = event.seq
        switch event.state {
        case .status:
            if let phase = event.phase { self.phase = phase }
        case .delta:
            hasDelta = true
            let delta = event.deltaText ?? ""
            if event.replace == true {
                text = delta
                sawReplaceInLinkEpoch = linkEpoch
                replaceRevision += 1
                activityBlocks.removeAll()
            } else {
                text += delta
            }
            if let message = event.message {
                let activity = message.content.filter { block in
                    switch block {
                    case .thinking, .tool: true
                    default: false
                    }
                }
                if !activity.isEmpty { activityBlocks = activity }
            }
        case .final, .aborted, .error:
            finalMessage = event.message
            endState = event.state
        }
    }
}
