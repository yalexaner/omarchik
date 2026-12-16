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
    var messages: [ChatMessage] = []
    var run: StreamingReply?
    var finishedReply: StreamingReply?
    var lastCompletedRun: String?
    var lastCompletedLogicalID: String?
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
        lastCompletedRun == id || lastCompletedLogicalID == id
    }

    mutating func markCompleted(id: String, logicalID: String? = nil) {
        lastCompletedRun = id
        lastCompletedLogicalID = logicalID ?? id
    }

    mutating func recordCompletedAlias(_ alias: String) {
        if lastCompletedRun == nil {
            lastCompletedRun = alias
        } else if lastCompletedLogicalID == nil || lastCompletedLogicalID == lastCompletedRun {
            lastCompletedLogicalID = alias
        }
    }

    mutating func reconcileRun(_ active: ChatHistory.ActiveRun?) {
        if let active, !matchesCompletedRun(active.runId) {
            var stream = run ?? StreamingReply(id: active.runId)
            if stream.id != active.runId { stream = StreamingReply(id: active.runId) }
            stream.text = active.text
            stream.sessionAbortable = active.sessionAbortable == true
            run = stream
        } else if let current = run {
            markCompleted(id: current.id, logicalID: current.logicalID)
            run = nil
        }
    }

    mutating func applyHistory(_ history: ChatHistory, finishedAtRequest: String?) {
        let incoming = Self.visible(history.messages ?? [])
        let overlap = incoming.first?.id.flatMap { first in messages.firstIndex { $0.id == first } }
        if let index = overlap, history.windowReset != true {
            messages = Array(messages.prefix(upTo: index)) + incoming
            if index == 0 { nextOffset = Self.olderOffset(history) }
        } else {
            messages = incoming
            nextOffset = Self.olderOffset(history)
        }
        if let completed = finishedReply, completed.id == finishedAtRequest {
            let committed = incoming.contains { message in
                guard message.role != "user" else { return false }
                if message.idempotencyKey == completed.id { return true }
                return completed.finalMessage?.id.map { $0 == message.id } ?? false
            }
            if committed { finishedReply = nil }
        }
    }

    static func olderOffset(_ history: ChatHistory) -> Int? {
        guard history.hasMore == true else { return nil }
        let offset = history.nextOffset ?? (history.messages ?? []).count
        return offset > 0 ? offset : nil
    }

    static func visible(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter { $0.role != "system" && $0.content.contains { $0 != .unknown && $0 != .text("") } }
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
