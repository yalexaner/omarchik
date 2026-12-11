import Foundation

struct Chat {
    var messages: [ChatMessage] = []
    var run: StreamingReply?
    var finishedReply: StreamingReply?
    var lastCompletedRun: String?
    var nextOffset: Int?
    var historyRequest: UUID?
    var loading = false
    var sending = false
    var stopping = false
    var error: String?
    var historyError: String?

    mutating func reconcileRun(_ active: ChatHistory.ActiveRun?) {
        if let active, active.runId != lastCompletedRun {
            var stream = run ?? StreamingReply(id: active.runId)
            if stream.id != active.runId { stream = StreamingReply(id: active.runId) }
            stream.text = active.text
            stream.sessionAbortable = active.sessionAbortable == true
            stream.needsSnapshot = false
            run = stream
        } else if let id = run?.id {
            lastCompletedRun = id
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
    var phase = "starting_model"
    var text = ""
    var sequence = -1
    var finalMessage: ChatMessage?
    var endState: ChatEvent.State?
    var sessionAbortable = false
    var needsSnapshot = false
    var hasDelta = false

    var isTerminal: Bool { endState != nil }

    mutating func apply(_ event: ChatEvent, missingDeltas: Bool = false) {
        sequence = event.seq
        if missingDeltas { needsSnapshot = true }
        switch event.state {
        case .status:
            if let phase = event.phase { self.phase = phase }
        case .delta:
            hasDelta = true
            let delta = event.deltaText ?? ""
            if event.replace == true {
                text = delta
                needsSnapshot = false
            } else if !needsSnapshot {
                text += delta
            }
        case .final, .aborted, .error:
            finalMessage = event.message
            endState = event.state
        }
    }
}
