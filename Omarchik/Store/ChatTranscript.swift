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

    var isTerminal: Bool { endState != nil }

    mutating func apply(_ event: ChatEvent, missingDeltas: Bool = false) {
        sequence = event.seq
        if missingDeltas { needsSnapshot = true }
        switch event.state {
        case .status:
            if let phase = event.phase { self.phase = phase }
        case .delta:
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
