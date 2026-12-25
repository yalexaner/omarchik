import Foundation

struct GatewayEndpoint: Equatable, Sendable {
    let url: URL
    let origin: String

    init(_ input: String) throws {
        guard var parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
            parts.scheme?.lowercased() == "wss",
            let host = parts.host?.lowercased(), !host.isEmpty,
            parts.user == nil, parts.password == nil
        else { throw GatewayError.invalidEndpoint }

        let explicitPort: Int?
        let hasColon = parts.string.flatMap { raw in
            parts.rangeOfHost.map { $0.upperBound < raw.endIndex && raw[$0.upperBound] == ":" }
        }
        if hasColon == true {
            guard let raw = parts.string, let portRange = parts.rangeOfPort, !portRange.isEmpty,
                raw[portRange].allSatisfy({ $0.isASCII && $0.isNumber }),
                let parsed = Int(raw[portRange]), (1...65535).contains(parsed)
            else { throw GatewayError.invalidEndpoint }
            explicitPort = parsed
        } else {
            guard parts.port.map({ (1...65535).contains($0) }) ?? true else { throw GatewayError.invalidEndpoint }
            explicitPort = parts.port
        }

        parts.scheme = "wss"
        parts.host = host
        parts.port = explicitPort == 443 ? nil : explicitPort
        parts.query = nil
        parts.fragment = nil
        while parts.percentEncodedPath.last == "/" { parts.percentEncodedPath.removeLast() }
        guard let url = parts.url else { throw GatewayError.invalidEndpoint }
        parts.path = ""
        guard let origin = parts.string else { throw GatewayError.invalidEndpoint }
        self.url = url
        self.origin = origin
    }
}

enum ConnectionState: Equatable, Sendable {
    case disconnected, connecting, pairingPending, scopeUpgradeRequired, connected
    case failed(String)

    var label: String {
        switch self {
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .pairingPending: "Pairing Pending"
        case .scopeUpgradeRequired: "Scope Upgrade Required"
        case .connected: "Connected"
        case .failed(let reason): reason
        }
    }

    var diagnosticCode: String {
        switch self {
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .pairingPending: "pairing_pending"
        case .scopeUpgradeRequired: "scope_upgrade_required"
        case .connected: "connected"
        case .failed: "failed"
        }
    }
}

enum GatewayError: String, LocalizedError, Equatable {
    case invalidEndpoint, disconnected, timedOut, invalidResponse, unsupportedProtocol
    case untrustedGateway, credentialsUnavailable, authentication, scopeMismatch, pairingRequired
    case frameTooLarge, startingUp, rateLimited, rejected

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Enter a valid wss:// Gateway URL."
        case .disconnected: "The Gateway disconnected."
        case .timedOut: "The Gateway did not respond in time."
        case .invalidResponse: "The Gateway returned an unsupported response."
        case .unsupportedProtocol: "This Gateway does not support protocol 4."
        case .untrustedGateway: "The Gateway’s TLS certificate could not be verified."
        case .credentialsUnavailable: "Omarchik could not access its Keychain credentials."
        case .authentication: "The Gateway rejected the credentials. Check the token or re-pair."
        case .scopeMismatch:
            "This Gateway requires updated permissions. Enter your Gateway Token and tap Connect to upgrade "
                + "without re-pairing."
        case .pairingRequired: "Approve this device on the Gateway, then tap Retry."
        case .frameTooLarge: "This message exceeds the Gateway’s size limit."
        case .startingUp: "The Gateway is still starting up."
        case .rateLimited: "The Gateway temporarily rate-limited authentication."
        case .rejected: "The Gateway rejected this request."
        }
    }

    var connectionCanRetry: Bool {
        switch self {
        case .timedOut, .disconnected, .startingUp, .rateLimited: true
        default: false
        }
    }

    var rejectsDeviceCredentials: Bool {
        self == .authentication || self == .scopeMismatch
    }
}

enum GatewayMethod: String, Sendable {
    case connect
    case sessionsList = "sessions.list"
    case sessionsCreate = "sessions.create"
    case chatHistory = "chat.history"
    case chatSend = "chat.send"
    case chatAbort = "chat.abort"
    case sessionsAbort = "sessions.abort"
}

struct GatewayRequest<Parameters: Encodable>: Encodable {
    let type = "req"
    let id: String
    let method: String
    let params: Parameters

    static func encode(id: String, method: GatewayMethod, params: Parameters) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(Self(id: id, method: method.rawValue, params: params))
    }
}

struct FrameHeader: Decodable {
    enum Kind: String, Decodable { case res, event, req }
    let type: Kind
    let id, event: String?
    let seq: Int?
}

struct EventPayload<Value: Decodable>: Decodable { let payload: Value }

struct ResponsePayload<Value: Decodable>: Decodable {
    let succeeded: Bool
    let payload: Value?
    let error: ResponseError?

    private enum CodingKeys: String, CodingKey {
        case succeeded = "ok"
        case payload, error
    }

    func value() throws -> Value {
        if let payload, succeeded { return payload }
        if succeeded { throw GatewayError.invalidResponse }
        throw error?.gatewayError ?? GatewayError.rejected
    }
}

struct ResponseError: Decodable {
    struct Details: Decodable {
        let code: String?
        let reason: String?
        let retryAfterMs: Int?
    }
    let code: String?
    let retryAfterMs: Int?
    let details: Details?

    var retryDelayMs: Int? {
        let value = details?.retryAfterMs ?? retryAfterMs
        return value.flatMap { $0 > 0 ? $0 : nil }
    }

    var isExplicitAuthInvalid: Bool {
        gatewayError == .authentication
            && (details?.code == "AUTH_INVALID" || (details?.code == nil && code == "AUTH_INVALID"))
    }

    var gatewayError: GatewayError {
        if details?.code == "AUTH_SCOPE_MISMATCH" || code == "AUTH_SCOPE_MISMATCH" {
            return .scopeMismatch
        }
        return switch details?.code ?? code {
        case "PAIRING_REQUIRED", "NOT_PAIRED": .pairingRequired
        case "PROTOCOL_MISMATCH", "UNSUPPORTED_PROTOCOL": .unsupportedProtocol
        case "AUTH_RATE_LIMITED": .rateLimited
        case let value? where value.hasPrefix("AUTH_") || value.hasPrefix("DEVICE_AUTH_"): .authentication
        case "DEVICE_IDENTITY_REQUIRED", "UNAUTHORIZED", "FORBIDDEN": .authentication
        default: code == "UNAVAILABLE" && details?.reason == "startup-sidecars" ? .startingUp : .rejected
        }
    }
}

struct ConnectChallenge: Decodable {
    let nonce: String
    let timestamp: Int64

    private enum CodingKeys: String, CodingKey {
        case nonce
        case timestamp = "ts"
    }
}

struct Hello: Decodable {
    struct Auth: Decodable { let deviceToken: String? }
    let type: String
    let `protocol`: Int
    let auth: Auth?
    let policy: GatewayPolicy

    private enum CodingKeys: String, CodingKey { case type, `protocol`, auth, policy }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        guard type == "hello-ok" else { throw GatewayError.invalidResponse }
        `protocol` = try values.decode(Int.self, forKey: .protocol)
        guard `protocol` == 4 else { throw GatewayError.unsupportedProtocol }
        policy = try values.decode(GatewayPolicy.self, forKey: .policy)
        auth = try values.decodeIfPresent(Auth.self, forKey: .auth)
    }
}

struct GatewayPolicy: Decodable, Equatable, Sendable {
    struct AttachmentLimits: Decodable, Equatable, Sendable { let maxBytes, maxImageBytes: Int }

    let maxPayload, maxBufferedBytes, tickIntervalMs: Int
    let attachments: AttachmentLimits?

    static let fallback = Self(
        maxPayload: 10_485_760, maxBufferedBytes: 32 * 1_024 * 1_024, tickIntervalMs: 30_000, attachments: nil
    )

    var receiveLimit: Int { max(maxPayload, 32 * 1_024 * 1_024) }
    var decodedImageLimit: Int { min(attachments?.maxBytes ?? 5_000_000, attachments?.maxImageBytes ?? 5_000_000) }
}

struct ChatSession: Codable, Hashable, Identifiable, Sendable {
    let key: String
    var displayName, title, derivedTitle, label, lastMessagePreview: String?
    var archived, incognito: Bool?
    var lastInteractionAt, updatedAt: Double?

    var id: String { key }
    var name: String { title ?? label ?? derivedTitle ?? displayName ?? "New Chat" }
    var date: Date? { (lastInteractionAt ?? updatedAt).map { Date(timeIntervalSince1970: $0 / 1_000) } }
}

struct SessionsList: Decodable, Sendable {
    let sessions: [ChatSession]
    let nextOffset: Int?
}

struct SessionCreated: Decodable, Sendable {
    let key: String
    let entry: ChatSession?

    private enum CodingKeys: String, CodingKey { case key, entry }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        key = try fields.decode(String.self, forKey: .key)
        entry = try? fields.decode(ChatSession.self, forKey: .entry)
    }
}

struct ChatHistory: Decodable, Sendable {
    let messages: [ChatMessage]?
    let kind, deltaCursor, olderCursor: String?
    let hasMore, windowReset: Bool?
    let nextOffset: Int?
    let inFlightRun: ActiveRun?

    struct ActiveRun: Decodable, Sendable {
        let runId: String
        let text: String
        let sessionAbortable: Bool?
    }
}

struct DeliveryMirror: Codable, Equatable, Sendable {
    let kind: String?
    let final: Bool?
    let phase: String?
    let fromModel: String?
    let toModel: String?
    let reason: String?

    init(
        kind: String? = nil, final: Bool? = nil, phase: String? = nil,
        fromModel: String? = nil, toModel: String? = nil, reason: String? = nil
    ) {
        self.kind = kind
        self.final = final
        self.phase = phase
        self.fromModel = fromModel
        self.toModel = toModel
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case kind, final, phase, fromModel, toModel, reason
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try? values.decodeIfPresent(String.self, forKey: .kind)
        final = try? values.decodeIfPresent(Bool.self, forKey: .final)
        phase = try? values.decodeIfPresent(String.self, forKey: .phase)
        fromModel = try? values.decodeIfPresent(String.self, forKey: .fromModel)
        toModel = try? values.decodeIfPresent(String.self, forKey: .toModel)
        reason = try? values.decodeIfPresent(String.self, forKey: .reason)
    }
}

struct ChatEvent: Decodable, Sendable {
    let sessionKey, runId: String
    let seq: Int
    let state: State
    let phase, deltaText, errorMessage, stopReason: String?
    let replace: Bool?
    let message: ChatMessage?

    enum State: String, Decodable, Sendable { case status, delta, final, aborted, error }
}

struct SessionMessageEvent: Decodable, Sendable {
    let sessionKey: String
    let message: ChatMessage

    private enum CodingKeys: String, CodingKey { case sessionKey, key, message }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let primary = try? values.decodeIfPresent(String.self, forKey: .sessionKey)
        let fallback = try? values.decodeIfPresent(String.self, forKey: .key)
        guard let sessionKey = [primary, fallback].compactMap(\.self).first(where: { !$0.isEmpty }) else {
            throw DecodingError.keyNotFound(
                CodingKeys.sessionKey,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing session key")
            )
        }
        self.sessionKey = sessionKey
        self.message = try values.decode(ChatMessage.self, forKey: .message)
    }
}

struct ChatSendResult: Decodable, Sendable { let runId: String? }
struct ChatAbortResult: Decodable, Sendable { let aborted: Bool }

struct SessionAbortResult: Decodable, Sendable {
    enum Status: String, Decodable, Sendable {
        case aborted
        case noActiveRun = "no-active-run"
    }
    let status: Status
    var abortResult: ChatAbortResult { ChatAbortResult(aborted: status == .aborted) }
}

struct ChatAttachment: Encodable, Sendable {
    enum Origin: String, Encodable, Sendable { case paste, file }
    let type = "image"
    let mimeType = "image/jpeg"
    let fileName: String
    let origin: Origin
    let content: Data
    let sizeBytes, width, height: Int
}
