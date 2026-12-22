import Foundation

extension GatewayClient {
    func listSessions(offset: Int = 0) async throws -> SessionsList {
        try await request(.sessionsList, SessionFilters(offset: offset))
    }

    func createSession(id: UUID) async throws -> SessionCreated {
        try await request(.sessionsCreate, CreateParameters(idempotencyKey: id.uuidString))
    }

    func history(for key: String, page: HistoryPage = .tail) async throws -> ChatHistory {
        let parameters: HistoryParameters
        switch page {
        case .tail: parameters = .init(sessionKey: key, offset: 0, limit: 40)
        case .older(let cursor): parameters = .init(sessionKey: key, cursor: cursor, limit: 40)
        case .offset(let offset): parameters = .init(sessionKey: key, offset: offset, limit: 40)
        case .delta(let cursor): parameters = .init(sessionKey: key, cursor: cursor)
        }
        return try await request(.chatHistory, parameters)
    }

    func send(_ draft: OutgoingMessage, to key: String) async throws -> ChatSendResult {
        try await request(
            .chatSend,
            SendParameters(
                sessionKey: key, message: draft.text, idempotencyKey: draft.id.uuidString,
                attachments: draft.attachments.isEmpty ? nil : draft.attachments
            )
        )
    }

    func sendTracked(_ draft: OutgoingMessage, to key: String) async throws -> ChatSendResult {
        try await requestTrackingDispatch(
            .chatSend,
            SendParameters(
                sessionKey: key, message: draft.text, idempotencyKey: draft.id.uuidString,
                attachments: draft.attachments.isEmpty ? nil : draft.attachments
            )
        )
    }

    func abort(session key: String, runID: String, sessionScoped: Bool) async throws -> ChatAbortResult {
        if sessionScoped {
            let result: SessionAbortResult = try await request(.sessionsAbort, SessionAbortParameters(key: key))
            return result.abortResult
        }
        return try await request(.chatAbort, AbortParameters(sessionKey: key, runId: runID))
    }
}

enum HistoryPage: Codable, Equatable, Sendable {
    case tail
    case older(String)
    case offset(Int)
    case delta(String)
}

struct ChatSendDispatchError: Error, Sendable {
    let underlying: any Error
    let dispatched: Bool
}

struct OutgoingMessage: Sendable {
    let id: UUID
    let text: String
    let attachments: [ChatAttachment]
}

private struct SessionFilters: Encodable, Sendable {
    let excludeSubagents = true
    let excludeCron = true
    let excludeSystem = true
    let includeDerivedTitles = true
    let includeLastMessage = true
    let sortBy = "lastInteractionAt"
    let limit = 100
    let offset: Int
}

private struct CreateParameters: Encodable, Sendable { let idempotencyKey: String }

private struct HistoryParameters: Encodable, Sendable {
    let sessionKey: String
    var offset: Int?
    var cursor: String?
    var limit: Int?
}

private struct SendParameters: Encodable, Sendable {
    let sessionKey: String
    let message: String
    let idempotencyKey: String
    let attachments: [ChatAttachment]?
    let deliver = false
}

private struct AbortParameters: Encodable, Sendable {
    let sessionKey: String
    let runId: String
    let userInitiated = true
}

private struct SessionAbortParameters: Encodable, Sendable {
    let key: String
    let userInitiated = true
}
