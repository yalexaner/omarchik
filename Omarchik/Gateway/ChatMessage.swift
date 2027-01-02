import Foundation

struct ChatMessage: Codable, Equatable, Sendable {
    let role: String
    let id: String?
    let content: [ChatBlock]
    let timestamp: Double?
    let idempotencyKey: String?
    let runId: String?
    let recordTimestampMs: Double?
    let stopReason: String?
    let customType: String?
    let display: Bool?
    let provider: String?
    let model: String?
    let deliveryMirror: DeliveryMirror?

    init(
        role: String,
        id: String? = nil,
        content: [ChatBlock],
        timestamp: Double? = nil,
        idempotencyKey: String? = nil,
        runId: String? = nil,
        recordTimestampMs: Double? = nil,
        stopReason: String? = nil,
        customType: String? = nil,
        display: Bool? = nil,
        provider: String? = nil,
        model: String? = nil,
        deliveryMirror: DeliveryMirror? = nil
    ) {
        self.role = role
        self.id = id
        self.content = content
        self.timestamp = timestamp
        self.idempotencyKey = idempotencyKey
        self.runId = runId
        self.recordTimestampMs = recordTimestampMs
        self.stopReason = stopReason
        self.customType = customType
        self.display = display
        self.provider = provider
        self.model = model
        self.deliveryMirror = deliveryMirror
    }

    private enum CodingKeys: String, CodingKey {
        case role, id, messageId, content, timestamp, text, message, idempotencyKey
        case runId, recordTimestampMs, stopReason, customType, display
        case provider, model
        case deliveryMirror = "openclawDeliveryMirror"
        case toolName, toolCallId, toolCall, toolResult, details
        case metadata = "__openclaw"
    }

    private struct NestedToolPayload: Decodable {
        let id: String?
        let toolCallId: String?
        let name: String?
        let toolName: String?
        let arguments: ToolJSON?
        let input: ToolJSON?
        let text: String?
        let content: ToolJSON?

        var detail: String? {
            if let text, !text.isEmpty { return text }
            for json in [arguments, input, content] {
                if let formatted = json?.formattedText, !formatted.isEmpty { return formatted }
            }
            return nil
        }

        func block(kind: ToolBlockKind) -> ChatBlock {
            .tool(kind: kind, callID: toolCallId ?? id, name: name ?? toolName ?? "Tool", detail: detail)
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self = Self.decode(from: values, fallbackRole: nil, inheritedMetaRunId: nil, allowPlaceholder: true)
    }

    private static func decode(
        from values: KeyedDecodingContainer<CodingKeys>, fallbackRole: String?,
        inheritedMetaRunId: String?, allowPlaceholder: Bool
    ) -> Self {
        let metadata = try? values.decode(OpenClawMetadata.self, forKey: .metadata)
        let explicitRole = try? values.decodeIfPresent(String.self, forKey: .role)
        let resolvedFallback = explicitRole ?? fallbackRole
        let resolvedMetaRunId = metadata?.runId ?? inheritedMetaRunId
        if let innerValues = try? values.nestedContainer(keyedBy: CodingKeys.self, forKey: .message) {
            let inner = Self.decode(
                from: innerValues, fallbackRole: resolvedFallback,
                inheritedMetaRunId: resolvedMetaRunId, allowPlaceholder: false
            )
            return Self.mergeNested(inner, outer: values, metadata: metadata, allowPlaceholder: allowPlaceholder)
        }

        let role = resolvedFallback ?? "unknown"
        let id =
            metadata?.id
            ?? (try? values.decode(String.self, forKey: .id))
            ?? (try? values.decode(String.self, forKey: .messageId))
        let idempotencyKey = metadata?.idempotencyKey ?? (try? values.decode(String.self, forKey: .idempotencyKey))
        let runId = resolvedMetaRunId ?? (try? values.decode(String.self, forKey: .runId))
        let recordTimestampMs =
            metadata?.recordTimestampMs ?? (try? values.decode(Double.self, forKey: .recordTimestampMs))
        let timestamp = try? values.decode(Double.self, forKey: .timestamp)
        let stopReason = try? values.decode(String.self, forKey: .stopReason)
        let customType = try? values.decode(String.self, forKey: .customType)
        let display = try? values.decode(Bool.self, forKey: .display)
        let provider = try? values.decode(String.self, forKey: .provider)
        let model = try? values.decode(String.self, forKey: .model)
        let deliveryMirror = try? values.decode(DeliveryMirror.self, forKey: .deliveryMirror)

        var blocks = Self.decodeContent(
            from: values, role: role, customType: customType, display: allowPlaceholder ? display : nil
        )
        Self.appendMedia(metadata?.media, to: &blocks)
        return Self(
            role: role, id: id, content: blocks, timestamp: timestamp,
            idempotencyKey: idempotencyKey, runId: runId, recordTimestampMs: recordTimestampMs,
            stopReason: stopReason, customType: customType, display: display,
            provider: provider, model: model, deliveryMirror: deliveryMirror
        )
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(role, forKey: .role)
        try values.encodeIfPresent(id, forKey: .id)
        try values.encode(content, forKey: .content)
        try values.encodeIfPresent(timestamp, forKey: .timestamp)
        try values.encodeIfPresent(idempotencyKey, forKey: .idempotencyKey)
        try values.encodeIfPresent(runId, forKey: .runId)
        try values.encodeIfPresent(recordTimestampMs, forKey: .recordTimestampMs)
        try values.encodeIfPresent(stopReason, forKey: .stopReason)
        try values.encodeIfPresent(customType, forKey: .customType)
        try values.encodeIfPresent(display, forKey: .display)
        try values.encodeIfPresent(provider, forKey: .provider)
        try values.encodeIfPresent(model, forKey: .model)
        try values.encodeIfPresent(deliveryMirror, forKey: .deliveryMirror)
    }

    func replacingContent(_ content: [ChatBlock]) -> Self {
        Self(
            role: role, id: id, content: content, timestamp: timestamp,
            idempotencyKey: idempotencyKey, runId: runId, recordTimestampMs: recordTimestampMs,
            stopReason: stopReason, customType: customType, display: display,
            provider: provider, model: model, deliveryMirror: deliveryMirror
        )
    }

    private static let legacyNoticePrefixes = [
        "model-fallback:", "model-fallback-restored:", "skill-workshop-notice:",
        "main-session-restart-recovery:", "restart-sentinel-notice:",
        "update-run-finished:", "media-completion-retained:"
    ]

    var isModelFallbackNotice: Bool {
        guard role == "assistant" else { return false }
        if deliveryMirror?.kind == "model-fallback" { return true }
        guard provider == "openclaw", model == "delivery-mirror", let key = idempotencyKey else { return false }
        return key.hasPrefix("model-fallback:") || key.hasPrefix("model-fallback-restored:")
    }

    var isOperationalNotice: Bool {
        guard role == "assistant" else { return false }
        if let mirror = deliveryMirror {
            if mirror.kind == "model-fallback" || mirror.kind == "plugin-notice" { return true }
            return mirror.kind == "message-tool-source-reply" && mirror.final != true
        }
        guard provider == "openclaw", model == "delivery-mirror", let key = idempotencyKey else { return false }
        return Self.legacyNoticePrefixes.contains(where: key.hasPrefix) || key.hasSuffix(":undelivered")
    }

    var isVisibleInTranscript: Bool {
        if role == "system" { return false }
        if role == "custom", display == false { return false }
        if content.contains(where: \.isVisible) { return true }
        return customType == "openclaw.nested-tool.v1" && display == true
    }

    func isAuthoritativeTerminal(for endState: ChatEvent.State) -> Bool {
        guard role == "assistant", !isOperationalNotice, stopReason != "toolUse" else { return false }
        switch endState {
        case .final:
            if stopReason == "stop" { return true }
            if stopReason == "length" { return hasVisibleProseOrImage && !hasToolBlock }
            guard stopReason == nil else { return false }
            return hasVisibleProseOrImage && !hasToolBlock
        case .aborted, .error:
            if stopReason == "aborted" || stopReason == "error" || stopReason == "stop" { return true }
            guard stopReason == nil else { return false }
            return hasVisibleNonToolContent
        case .status, .delta:
            return false
        }
    }

    func commitsPending(_ reply: StreamingReply) -> Bool {
        let endState = reply.endState ?? .final
        guard isAuthoritativeTerminal(for: endState) else { return false }
        let hasReplyProse =
            !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || reply.finalMessage?.hasVisibleProse == true
        if hasReplyProse, !hasVisibleProse { return false }
        if let overlayImages = reply.finalMessage?.visibleImageBlocks, !overlayImages.isEmpty {
            let historyImages = visibleImageBlocks
            if !overlayImages.allSatisfy({ historyImages.contains($0) }) { return false }
        }
        return true
    }

    var visibleImageBlocks: [ChatBlock] {
        content.filter { block in
            switch block {
            case .image, .remoteImage, .unavailableImage: true
            default: false
            }
        }
    }

    var hasVisibleProse: Bool {
        content.contains { block in
            if case .text(let value) = block {
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
    }

    var hasVisibleProseOrImage: Bool {
        content.contains { block in
            switch block {
            case .text(let value): !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .image, .remoteImage, .unavailableImage: true
            default: false
            }
        }
    }

    private var hasVisibleNonToolContent: Bool {
        content.contains { block in
            switch block {
            case .text(let value): !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .thinking(let value): !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .image, .remoteImage, .unavailableImage: true
            default: false
            }
        }
    }

    private var hasToolBlock: Bool {
        content.contains { block in
            if case .tool = block { return true }
            return false
        }
    }

    private static func mergeNested(
        _ inner: Self, outer values: KeyedDecodingContainer<CodingKeys>,
        metadata: OpenClawMetadata?, allowPlaceholder: Bool
    ) -> Self {
        let outerID =
            metadata?.id
            ?? (try? values.decode(String.self, forKey: .messageId))
            ?? (try? values.decode(String.self, forKey: .id))
        let outerIdemp = metadata?.idempotencyKey ?? (try? values.decode(String.self, forKey: .idempotencyKey))
        let outerRun = metadata?.runId ?? (try? values.decode(String.self, forKey: .runId))
        let outerRecMs = metadata?.recordTimestampMs ?? (try? values.decode(Double.self, forKey: .recordTimestampMs))
        let mergedCustomType = inner.customType ?? (try? values.decode(String.self, forKey: .customType))
        let mergedDisplay = inner.display ?? (try? values.decode(Bool.self, forKey: .display))
        var mergedContent = inner.content
        let hasToolOrText = mergedContent.contains { block in
            switch block {
            case .tool: true
            case .text(let value): !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .thinking(let value): !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default: false
            }
        }
        if mergedCustomType == "openclaw.nested-tool.v1", !hasToolOrText {
            let innerContainer = try? values.nestedContainer(keyedBy: CodingKeys.self, forKey: .message)
            let fallback = innerContainer.map { decodeNestedToolFallback(from: $0, display: nil) } ?? []
            let resolved =
                fallback.isEmpty
                ? decodeNestedToolFallback(
                    from: values, display: allowPlaceholder && mergedContent.isEmpty ? mergedDisplay : nil
                )
                : fallback
            mergedContent = resolved + mergedContent
        }
        appendMedia(metadata?.media, to: &mergedContent)
        return Self(
            role: inner.role,
            id: inner.id ?? outerID,
            content: mergedContent,
            timestamp: inner.timestamp ?? (try? values.decode(Double.self, forKey: .timestamp)),
            idempotencyKey: inner.idempotencyKey ?? outerIdemp,
            runId: inner.runId ?? outerRun,
            recordTimestampMs: inner.recordTimestampMs ?? outerRecMs,
            stopReason: inner.stopReason ?? (try? values.decode(String.self, forKey: .stopReason)),
            customType: mergedCustomType,
            display: mergedDisplay,
            provider: inner.provider ?? (try? values.decode(String.self, forKey: .provider)),
            model: inner.model ?? (try? values.decode(String.self, forKey: .model)),
            deliveryMirror: inner.deliveryMirror ?? (try? values.decode(DeliveryMirror.self, forKey: .deliveryMirror))
        )
    }

    private static func appendMedia(_ media: [OpenClawMediaFact]?, to blocks: inout [ChatBlock]) {
        for item in media ?? [] where item.kind == "image" {
            let block = item.url.map(ChatBlock.remoteImage) ?? .unavailableImage
            if !blocks.contains(block) { blocks.append(block) }
        }
    }

    private static func decodeContent(
        from values: KeyedDecodingContainer<CodingKeys>,
        role: String, customType: String?, display: Bool?
    ) -> [ChatBlock] {
        var blocks: [ChatBlock]
        if let decoded = try? values.decode([ChatBlock].self, forKey: .content) {
            blocks = decoded
        } else {
            let text =
                (try? values.decode(String.self, forKey: .content))
                ?? (try? values.decode(String.self, forKey: .text)) ?? ""
            blocks = text.isEmpty ? [] : [.text(text)]
        }

        let isToolRole = ["toolResult", "tool", "tool_result"].contains(role)
        if isToolRole, let toolName = try? values.decode(String.self, forKey: .toolName), !toolName.isEmpty {
            let callID = try? values.decode(String.self, forKey: .toolCallId)
            let header = ChatBlock.tool(kind: .result, callID: callID, name: toolName, detail: nil)
            if !blocks.contains(header) { blocks.insert(header, at: 0) }
        }

        if !blocks.contains(where: \.isVisible), customType == "openclaw.nested-tool.v1" {
            blocks = decodeNestedToolFallback(from: values, display: display)
        }
        return blocks
    }

    private static func decodeNestedToolFallback(
        from values: KeyedDecodingContainer<CodingKeys>, display: Bool?
    ) -> [ChatBlock] {
        var fallback: [ChatBlock] = []
        if let call = try? values.decode(NestedToolPayload.self, forKey: .toolCall) {
            fallback.append(call.block(kind: .call))
        }
        if let result = try? values.decode(NestedToolPayload.self, forKey: .toolResult) {
            fallback.append(result.block(kind: .result))
        }
        if fallback.isEmpty, let details = try? values.decode(NestedToolPayload.self, forKey: .details) {
            fallback.append(details.block(kind: .call))
        }
        if fallback.isEmpty, display == true {
            fallback.append(.tool(kind: .call, callID: nil, name: "Tool activity", detail: nil))
        }
        return fallback
    }
}

private struct OpenClawMetadata: Decodable {
    let id: String?
    let idempotencyKey: String?
    let runId: String?
    let recordTimestampMs: Double?
    let media: [OpenClawMediaFact]?

    private enum CodingKeys: String, CodingKey {
        case id, idempotencyKey, runId, recordTimestampMs, media
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try? values.decodeIfPresent(String.self, forKey: .id)
        idempotencyKey = try? values.decodeIfPresent(String.self, forKey: .idempotencyKey)
        runId = try? values.decodeIfPresent(String.self, forKey: .runId)
        recordTimestampMs = try? values.decodeIfPresent(Double.self, forKey: .recordTimestampMs)
        media = try? values.decodeIfPresent([OpenClawMediaFact].self, forKey: .media)
    }
}

private struct OpenClawMediaFact: Decodable {
    let kind: String?
    let url: String?
}
