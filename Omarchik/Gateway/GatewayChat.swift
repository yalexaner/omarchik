import Foundation

extension GatewayClient {
    func listSessions(offset: Int = 0) async throws -> SessionsList {
        try await request(.sessionsList, SessionFilters(offset: offset))
    }

    func createSession(id: UUID) async throws -> SessionCreated {
        try await request(.sessionsCreate, CreateParameters(idempotencyKey: id.uuidString))
    }

    func history(for key: String, offset: Int = 0) async throws -> ChatHistory {
        try await request(.chatHistory, HistoryParameters(sessionKey: key, offset: offset))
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

    func abort(session key: String, runID: String, sessionScoped: Bool) async throws -> ChatAbortResult {
        if sessionScoped {
            let result: SessionAbortResult = try await request(.sessionsAbort, SessionAbortParameters(key: key))
            return result.abortResult
        }
        return try await request(.chatAbort, AbortParameters(sessionKey: key, runId: runID))
    }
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
    let offset: Int
    let limit = 40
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
