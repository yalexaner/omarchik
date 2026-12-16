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

struct PendingReply: Equatable {
    var reply: StreamingReply
    var anchorMessageID: String?
    var refreshedAfterTerminal = false
}

struct Chat {
    static let maxCompletedRunIDs = 32
    static let maxFinishedReplies = 8

    var messages: [ChatMessage] = []
    var run: StreamingReply?
    var finishedReplies: [PendingReply] = []
    var completedRunIDs: [String] = []
    var nextOffset: Int?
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

    mutating func recordFinishedReply(_ stream: StreamingReply) {
        if stream.endState == .error, stream.finalMessage == nil, stream.text.isEmpty {
            return
        }
        finishedReplies.append(PendingReply(reply: stream, anchorMessageID: messages.last?.id))
        reconcileFinishedReplies()
        if finishedReplies.count > Self.maxFinishedReplies {
            finishedReplies.removeFirst(finishedReplies.count - Self.maxFinishedReplies)
        }
    }

    mutating func reconcileRun(_ active: ChatHistory.ActiveRun?) {
        if let active {
            if matchesCompletedRun(active.runId) {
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
            markCompleted(id: current.id, logicalID: current.logicalID)
            run = nil
        }
    }

    mutating func applyHistory(_ history: ChatHistory, finishedIDsAtRequest: Set<String> = []) {
        let incoming = Self.visible(history.messages ?? [])
        let overlap = incoming.first?.id.flatMap { first in messages.firstIndex { $0.id == first } }
        if let index = overlap, history.windowReset != true {
            messages = Array(messages.prefix(upTo: index)) + incoming
            if index == 0 { nextOffset = Self.olderOffset(history) }
        } else {
            messages = incoming
            nextOffset = Self.olderOffset(history)
        }
        reconcileFinishedReplies(
            inFlightRunID: history.inFlightRun?.runId,
            markRefreshedIDs: finishedIDsAtRequest,
            authoritativeAbsence: true
        )
    }

    mutating func reconcileFinishedReplies(
        inFlightRunID: String? = nil,
        markRefreshedIDs: Set<String> = [],
        authoritativeAbsence: Bool = false
    ) {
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
            if let key = message.idempotencyKey, candidates.contains(key) {
                return true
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

    static func olderOffset(_ history: ChatHistory) -> Int? {
        guard history.hasMore == true else { return nil }
        let offset = history.nextOffset ?? (history.messages ?? []).count
        return offset > 0 ? offset : nil
    }

    static func visible(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter(\.isVisibleInTranscript)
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
