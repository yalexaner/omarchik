import SwiftUI

struct UserMessageView: View {
    let message: ChatMessage
    var isConnected = true
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?

    var body: some View {
        let parts = ChatMessageParts(message.content, messageID: message.id)
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                ChatImageStripView(
                    images: parts.images, isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage
                )
                ForEach(Array(parts.otherBlocks.enumerated()), id: \.offset) { _, block in
                    if case .text(let text) = block, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(text)
                            .textSelection(.enabled)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(.tint.opacity(0.14), in: .rect(cornerRadius: 18))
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
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?
    @State private var liveExpanded = false
    @State private var completedExpanded = false

    var body: some View {
        let parts = ChatMessageParts(
            AssistantTurnPresentation.visibleFinalBlocks(in: turn.finalMessage),
            messageID: turn.finalMessage?.id, resolveRemoteID: turn.messageID(forRemoteImage:)
        )
        let prose = prose(from: parts.otherBlocks)
        VStack(alignment: .leading, spacing: 10) {
            activityContent
            VStack(alignment: .leading, spacing: 4) {
                ChatImageStripView(
                    images: parts.images, isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage
                )
                ForEach(prose.indices, id: \.self) { index in
                    ChatMarkdownView(text: prose[index])
                }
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

    private func prose(from blocks: [ChatBlock]) -> [String] {
        if let live = turn.liveState, live.isActive { return live.text.isEmpty ? [] : [live.text] }
        let text = blocks.compactMap { block -> String? in
            if case .text(let value) = block { return value }
            return nil
        }
        if text.isEmpty, let fallback = AssistantTurnPresentation.fallbackProse(for: turn) { return [fallback] }
        return text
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

}

struct StandaloneMessageView: View {
    let message: ChatMessage
    var isConnected = true
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?

    var body: some View {
        let parts = ChatMessageParts(message.content, messageID: message.id)
        VStack(alignment: .leading, spacing: 4) {
            ChatImageStripView(
                images: parts.images, isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage
            )
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(parts.otherBlocks.enumerated()), id: \.offset) { _, block in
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
                    default:
                        EmptyView()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
