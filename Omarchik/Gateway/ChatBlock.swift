import Foundation

enum ToolBlockKind: String, Codable, Equatable, Sendable {
    case call
    case result
}

enum ChatBlock: Codable, Equatable, Sendable {
    case text(String)
    case thinking(String)
    case tool(kind: ToolBlockKind, callID: String?, name: String, detail: String?)
    case image(Data)
    case remoteImage(String)
    case unavailableImage
    case unknown

    private enum CodingKeys: String, CodingKey {
        case type, text, thinking, name, toolName, id, toolCallId
        case data, content, source, url, arguments, input, partialJson
    }

    private struct ImageSource: Decodable {
        let data: String?
        let url: String?
    }

    init(from decoder: Decoder) throws {
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else {
            self = .unknown
            return
        }
        switch try? values.decode(String.self, forKey: .type) {
        case "text":
            self = .text((try? values.decode(String.self, forKey: .text)) ?? "")
        case "thinking", "reasoning":
            self = .thinking(
                (try? values.decode(String.self, forKey: .thinking))
                    ?? (try? values.decode(String.self, forKey: .text)) ?? ""
            )
        case "toolCall", "toolUse", "tool_use":
            self = Self.decodeTool(kind: .call, from: values)
        case "toolResult", "tool_result":
            self = Self.decodeTool(kind: .result, from: values)
        case "image", "image_url":
            self = Self.decodeImage(from: values)
        default:
            self = .unknown
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try values.encode("text", forKey: .type)
            try values.encode(text, forKey: .text)
        case .thinking(let text):
            try values.encode("thinking", forKey: .type)
            try values.encode(text, forKey: .thinking)
        case .tool(let kind, let callID, let name, let detail):
            try values.encode(kind == .call ? "toolCall" : "toolResult", forKey: .type)
            try values.encodeIfPresent(callID, forKey: .toolCallId)
            try values.encode(name, forKey: .name)
            try values.encodeIfPresent(detail, forKey: .text)
        case .image(let data):
            try values.encode("image", forKey: .type)
            try values.encode(data, forKey: .data)
        case .remoteImage(let url):
            try values.encode("image", forKey: .type)
            try values.encode(url, forKey: .url)
        case .unavailableImage:
            try values.encode("image", forKey: .type)
        case .unknown:
            try values.encode("unknown", forKey: .type)
        }
    }

    var isVisible: Bool {
        switch self {
        case .unknown:
            false
        case .text(let value):
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .thinking(let value):
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .tool, .image, .remoteImage, .unavailableImage:
            true
        }
    }

    private static func decodeTool(
        kind: ToolBlockKind, from values: KeyedDecodingContainer<CodingKeys>
    ) -> Self {
        let callID =
            (try? values.decode(String.self, forKey: .toolCallId))
            ?? (try? values.decode(String.self, forKey: .id))
        let name =
            (try? values.decode(String.self, forKey: .name))
            ?? (try? values.decode(String.self, forKey: .toolName)) ?? "Tool"
        return .tool(kind: kind, callID: callID, name: name, detail: toolDetail(from: values))
    }

    private static func decodeImage(from values: KeyedDecodingContainer<CodingKeys>) -> Self {
        let source = try? values.decode(ImageSource.self, forKey: .source)
        let raw =
            (try? values.decode(String.self, forKey: .data))
            ?? (try? values.decode(String.self, forKey: .content)) ?? source?.data
        if let raw, let data = Data(base64Encoded: raw) {
            return .image(data)
        }
        if let url = source?.url ?? (try? values.decode(String.self, forKey: .url)) {
            return .remoteImage(url)
        }
        return .unavailableImage
    }

    private static func toolDetail(from values: KeyedDecodingContainer<CodingKeys>) -> String? {
        var sawEmptyString = false
        for key in [CodingKeys.arguments, .input, .partialJson, .text, .content] {
            if let text = try? values.decode(String.self, forKey: key) {
                if !text.isEmpty { return text }
                sawEmptyString = true
                continue
            }
            if let json = try? values.decodeIfPresent(ToolJSON.self, forKey: key) { return json.formattedText }
        }
        return sawEmptyString ? "" : nil
    }
}

enum ToolJSON: Codable {
    case object([String: ToolJSON])
    case array([ToolJSON])
    case string(String)
    case integer(Int64)
    case number(Double)
    case boolean(Bool)
    case null

    init(from decoder: Decoder) throws {
        let values = try decoder.singleValueContainer()
        if values.decodeNil() {
            self = .null
        } else if let value = try? values.decode(String.self) {
            self = .string(value)
        } else if let value = try? values.decode(Bool.self) {
            self = .boolean(value)
        } else if let value = try? values.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? values.decode(Double.self) {
            self = .number(value)
        } else if let value = try? values.decode([Self].self) {
            self = .array(value)
        } else {
            self = .object(try values.decode([String: Self].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.singleValueContainer()
        switch self {
        case .object(let value): try values.encode(value)
        case .array(let value): try values.encode(value)
        case .string(let value): try values.encode(value)
        case .integer(let value): try values.encode(value)
        case .number(let value): try values.encode(value)
        case .boolean(let value): try values.encode(value)
        case .null: try values.encodeNil()
        }
    }

    var formattedText: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).flatMap { String(bytes: $0, encoding: .utf8) }
    }
}
