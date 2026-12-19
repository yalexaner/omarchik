import SwiftUI

struct UserMessageView: View {
    let message: ChatMessage
    var isConnected = true
    var loadImage: ((String, String, GatewayImageVariant) async throws -> Data)?
    var onOpenImage: ((PresentedChatImage) -> Void)?

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 8) {
                ForEach(Array(message.content.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .text(let text):
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            Text(text)
                                .textSelection(.enabled)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(.tint.opacity(0.14), in: .rect(cornerRadius: 18))
                        }
                    case .image, .remoteImage, .unavailableImage:
                        ChatImageBlockView(
                            block: block, messageID: message.id, isConnected: isConnected,
                            loadImage: loadImage, onOpenImage: onOpenImage
                        )
                    default:
                        EmptyView()
                    }
                }
            }
        }
    }
}

enum AssistantTurnPresentation {
    static func visibleFinalBlocks(in message: ChatMessage?) -> [ChatBlock] {
        guard let message else { return [] }
        return message.content.filter { block in
            switch block {
            case .text(let value): !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .image, .remoteImage, .unavailableImage: true
            default: false
            }
        }
    }

    static func fallbackProse(for turn: AssistantTurn) -> String? {
        guard turn.finalMessage?.hasVisibleProse != true,
            let text = turn.liveState?.text,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    static func isAborted(_ turn: AssistantTurn) -> Bool {
        turn.liveState?.endState == .aborted || turn.finalMessage?.stopReason == "aborted"
    }

    static func visibleLiveActivity(in live: LiveTurnState) -> [ChatBlock] {
        live.activityBlocks.filter(\.isVisible)
    }

    static func canExpandLive(_ turn: AssistantTurn, live: LiveTurnState) -> Bool {
        !turn.workSteps.isEmpty || !visibleLiveActivity(in: live).isEmpty
    }

    static func liveSummaryText(_ live: LiveTurnState) -> String {
        if let latest = visibleLiveActivity(in: live).last {
            switch latest {
            case .tool(_, _, let name, _):
                return "Using \(name)…"
            case .thinking(let text):
                let firstLine =
                    text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
                return firstLine.isEmpty ? "Thinking…" : firstLine
            default:
                break
            }
        }
        return live.phase.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

struct AssistantTurnView: View {
    let turn: AssistantTurn
    var isConnected = true
    var loadImage: ((String, String, GatewayImageVariant) async throws -> Data)?
    var onOpenImage: ((PresentedChatImage) -> Void)?
    @State private var liveExpanded = false
    @State private var completedExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            activityContent
            finalContentView(blocks: finalImages)
            ForEach(prose.indices, id: \.self) { index in
                ChatMarkdownView(text: prose[index])
            }
            if turn.liveState?.isActive != true, AssistantTurnPresentation.isAborted(turn) {
                Text("Stopped")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var activityContent: some View {
        if let live = turn.liveState, live.isActive {
            liveActivityHeader(live)
            if liveExpanded, AssistantTurnPresentation.canExpandLive(turn, live: live) {
                TurnWorkTrailView(
                    steps: turn.workSteps, liveActivity: AssistantTurnPresentation.visibleLiveActivity(in: live),
                    isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage
                )
            }
        } else if let summary = turn.summaryLabel {
            completedDisclosureHeader(summary)
            if completedExpanded {
                TurnWorkTrailView(
                    steps: turn.workSteps, liveActivity: [],
                    isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage
                )
            }
        }
    }

    private var prose: [String] {
        if let live = turn.liveState, live.isActive { return live.text.isEmpty ? [] : [live.text] }
        let text = AssistantTurnPresentation.visibleFinalBlocks(in: turn.finalMessage).compactMap { block in
            if case .text(let value) = block { return value }
            return nil
        }
        if text.isEmpty, let fallback = AssistantTurnPresentation.fallbackProse(for: turn) { return [fallback] }
        return text
    }

    private var finalImages: [ChatBlock] {
        AssistantTurnPresentation.visibleFinalBlocks(in: turn.finalMessage).filter {
            switch $0 {
            case .image, .remoteImage, .unavailableImage: true
            default: false
            }
        }
    }

    private func liveActivityHeader(_ live: LiveTurnState) -> some View {
        let canExpand = AssistantTurnPresentation.canExpandLive(turn, live: live)
        return Button {
            guard canExpand else { return }
            withAnimation(.easeInOut(duration: 0.16)) { liveExpanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(AssistantTurnPresentation.liveSummaryText(live))
                    .lineLimit(1)
                if canExpand {
                    Image(systemName: liveExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(!canExpand)
    }

    private func completedDisclosureHeader(_ summary: String) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { completedExpanded.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(summary)
                Image(systemName: completedExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func finalContentView(blocks: [ChatBlock]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .image, .remoteImage, .unavailableImage:
                    let resolvedID: String? =
                        if case .remoteImage(let source) = block {
                            turn.messageID(forRemoteImage: source)
                        } else {
                            turn.finalMessage?.id
                        }
                    ChatImageBlockView(
                        block: block, messageID: resolvedID, isConnected: isConnected,
                        loadImage: loadImage, onOpenImage: onOpenImage
                    )
                default:
                    EmptyView()
                }
            }
        }
    }
}

struct StandaloneMessageView: View {
    let message: ChatMessage
    var isConnected = true
    var loadImage: ((String, String, GatewayImageVariant) async throws -> Data)?
    var onOpenImage: ((PresentedChatImage) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(message.content.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let text):
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ChatMarkdownView(text: text)
                    }
                case .thinking(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        Text(trimmed).font(.callout.italic()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                case .tool(let kind, _, let name, let detail):
                    ExpandableToolRow(kind: kind, name: name, detail: detail)
                case .image, .remoteImage, .unavailableImage:
                    ChatImageBlockView(
                        block: block, messageID: message.id, isConnected: isConnected,
                        loadImage: loadImage, onOpenImage: onOpenImage
                    )
                case .unknown:
                    EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChatImageBlockView: View {
    let block: ChatBlock
    let messageID: String?
    let isConnected: Bool
    let loadImage: ((String, String, GatewayImageVariant) async throws -> Data)?
    let onOpenImage: ((PresentedChatImage) -> Void)?

    var body: some View {
        switch block {
        case .image(let bytes):
            Button {
                onOpenImage?(PresentedChatImage(preview: bytes))
            } label: {
                Thumbnail(data: bytes, pixels: 512)
                    .scaledToFit()
                    .frame(maxWidth: 250, maxHeight: 220)
                    .clipShape(.rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)
        case .remoteImage(let source):
            HistoricalImage(
                source: source, messageID: messageID, isConnected: isConnected,
                fetch: { src, variant in
                    guard let id = messageID, let loader = loadImage else { throw GatewayError.invalidResponse }
                    return try await loader(src, id, variant)
                },
                onOpen: onOpenImage
            )
        case .unavailableImage:
            Label("Image attachment", systemImage: "photo").foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }
}

struct HistoricalImage: View {
    struct Identity: Equatable, Sendable {
        let messageID: String?
        let source: String
    }

    struct LoadKey: Equatable, Sendable {
        let identity: Identity
        let isConnected: Bool
        let attempt: Int
    }

    let source: String
    let messageID: String?
    let isConnected: Bool
    let fetch: ((String, GatewayImageVariant) async throws -> Data)?
    var onOpen: ((PresentedChatImage) -> Void)?
    @State private var bytes: Data?
    @State private var loadedIdentity: Identity?
    @State private var failedIdentity: Identity?
    @State private var attempt = 0

    var body: some View {
        let identity = Identity(messageID: messageID, source: source)
        Group {
            if let bytes, loadedIdentity == identity {
                Button {
                    let loadOriginal: (() async throws -> Data)? = fetch.map { loader in
                        { try await loader(source, .original) }
                    }
                    onOpen?(PresentedChatImage(preview: bytes, loadOriginal: loadOriginal))
                } label: {
                    Thumbnail(data: bytes, pixels: 512)
                        .scaledToFit()
                        .frame(maxWidth: 250, maxHeight: 220)
                        .clipShape(.rect(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            } else if failedIdentity == identity, isConnected, fetch != nil {
                Button("Retry image", systemImage: "arrow.clockwise") { attempt += 1 }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            } else {
                Label("Image attachment", systemImage: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: LoadKey(identity: identity, isConnected: isConnected, attempt: attempt)) {
            if loadedIdentity != identity {
                (bytes, loadedIdentity, failedIdentity) = (nil, nil, nil)
            }
            guard bytes == nil, let fetch else { return }
            failedIdentity = nil
            do {
                let fetched = try await fetch(source, .thumbnail)
                guard !Task.isCancelled else { return }
                bytes = fetched
                loadedIdentity = identity
            } catch {
                if !Task.isCancelled { failedIdentity = identity }
            }
        }
    }
}

struct Thumbnail: View {
    let data: Data
    let pixels: Int
    @State private var preview: CGImage?

    private struct Key: Equatable {
        let data: Data
        let pixels: Int
    }

    var body: some View {
        Group {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().accessibilityLabel("Attached image")
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: Key(data: data, pixels: pixels)) {
            preview = nil
            let image = await ChatThumbnailCache.shared.image(data, pixels: pixels)
            if !Task.isCancelled { preview = image }
        }
    }
}
