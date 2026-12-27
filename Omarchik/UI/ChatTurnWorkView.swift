import SwiftUI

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

    static func terminalProse(for turn: AssistantTurn) -> [String] {
        let text = visibleFinalBlocks(in: turn.finalMessage).compactMap { block -> String? in
            if case .text(let value) = block { return value }
            return nil
        }
        if text.isEmpty, let fallback = fallbackProse(for: turn) { return [fallback] }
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

    static func streamContext(for turn: AssistantTurn) -> ChatMarkdownStreamContext {
        ChatMarkdownStreamContext(
            turnID: turn.id,
            replaceRevision: turn.liveState?.replaceRevision ?? 0,
            stepRevision: turn.liveState?.stepRevision,
            isLive: turn.liveState?.isActive == true
        )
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
        if !live.text.isEmpty { return "Writing…" }
        if live.stepRevision > 0 || live.hasPendingClearedStep { return "Working…" }
        let trimmedPhase = live.phase.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPhase.isEmpty {
            return trimmedPhase.replacingOccurrences(of: "_", with: " ").capitalized
        }
        return "Preparing…"
    }
}

struct TurnWorkTrailView: View {
    var rowID = ""
    let steps: [TurnStep]
    let liveActivity: [ChatBlock]
    let isConnected: Bool
    let loadImage: ChatImageFetch?
    let onOpenImage: ((PresentedChatImage) -> Void)?
    var onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void = { $0() }
    var uiState: ChatTranscriptUIState?

    private var visibleLiveActivity: [ChatBlock] {
        ChatTimelineBuilder.unmatchedLiveActivity(from: liveActivity, excluding: steps)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1)
                .fill(.separator)
                .frame(width: 2)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(steps) { step in
                    TurnStepRow(
                        rowID: rowID, step: step, isConnected: isConnected,
                        loadImage: loadImage, onOpenImage: onOpenImage,
                        onAnimatedRowResize: onAnimatedRowResize, uiState: uiState
                    )
                }
                ForEach(Array(visibleLiveActivity.enumerated()), id: \.offset) { offset, block in
                    switch block {
                    case .thinking(let text):
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            Text(trimmed)
                                .font(.callout.italic())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    case .tool(let kind, let callID, let name, let detail):
                        let key = ChatTurnWorkKeys.toolKey(
                            rowID: rowID, kind: kind, callID: callID, name: name, fallback: "live-\(offset)"
                        )
                        ExpandableToolRow(
                            kind: kind, name: name, detail: detail, stateKey: key,
                            uiState: uiState, onAnimatedRowResize: onAnimatedRowResize
                        )
                    default:
                        EmptyView()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 2)
    }
}

private struct TurnStepRow: View {
    let rowID: String
    let step: TurnStep
    let isConnected: Bool
    let loadImage: ChatImageFetch?
    let onOpenImage: ((PresentedChatImage) -> Void)?
    let onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void
    let uiState: ChatTranscriptUIState?

    var body: some View {
        switch step {
        case .thinking(_, let text):
            Text(text)
                .font(.callout.italic())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        case .narration(let id, let text):
            let key = rowID.isEmpty ? nil : ChatTranscriptUIState.scopedKey(rowID: rowID, child: "narration-\(id)")
            ChatMarkdownView(text: text, stateKey: key, uiState: uiState)
                .font(.callout)
                .foregroundStyle(.secondary)
        case .tool(let id, let kind, let callID, let name, let detail):
            let key = ChatTurnWorkKeys.toolKey(
                rowID: rowID, kind: kind, callID: callID, name: name, fallback: "step-\(id)"
            )
            ExpandableToolRow(
                kind: kind, name: name, detail: detail, stateKey: key,
                uiState: uiState, onAnimatedRowResize: onAnimatedRowResize
            )
        case .images(let id, let messageID, let blocks):
            let key = rowID.isEmpty ? nil : ChatTranscriptUIState.scopedKey(rowID: rowID, child: "step-img-\(id)")
            ChatImageStripView(
                images: ChatMessageParts(blocks, messageID: messageID).images,
                isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage,
                stateKey: key, uiState: uiState
            )
        }
    }
}

enum ChatTurnWorkKeys {
    static func toolKey(
        rowID: String, kind: ToolBlockKind, callID: String?, name: String, fallback: String
    ) -> String? {
        guard !rowID.isEmpty else { return nil }
        if let callID, !callID.isEmpty {
            return ChatTranscriptUIState.scopedKey(rowID: rowID, child: "tool:\(kind.rawValue):\(callID)")
        }
        return ChatTranscriptUIState.scopedKey(rowID: rowID, child: "tool:\(kind.rawValue):anon:\(fallback):\(name)")
    }
}

struct ExpandableToolRow: View {
    let kind: ToolBlockKind
    let name: String
    let detail: String?
    var stateKey: String?
    var uiState: ChatTranscriptUIState?
    var onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void = { $0() }
    @State private var localExpanded = false

    private var expanded: Bool {
        if let stateKey, let uiState { return uiState.isToolExpanded(key: stateKey) }
        return localExpanded
    }

    private var iconName: String {
        kind == .call ? "wrench" : "checkmark.circle"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let detail, !detail.isEmpty {
                Button {
                    onAnimatedRowResize {
                        if let stateKey, let uiState {
                            uiState.toggleToolExpanded(key: stateKey)
                        } else {
                            localExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: iconName)
                        Text(name).lineLimit(1)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                if expanded {
                    ScrollView(.horizontal) {
                        Text(verbatim: detail)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 8))
                }
            } else {
                Label(name, systemImage: iconName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct OperationalNoticeBanner: View {
    let message: ChatMessage

    private var noticeText: String {
        message.content.compactMap { block -> String? in
            if case .text(let value) = block {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }.joined(separator: "\n\n")
    }

    private var iconName: String {
        let isFallback =
            message.deliveryMirror?.kind == "model-fallback"
            || message.idempotencyKey?.hasPrefix("model-fallback") == true
        return isFallback ? "arrow.trianglehead.2.clockwise" : "info.circle"
    }

    var body: some View {
        if !noticeText.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: iconName)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                Text(noticeText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                Color.orange.opacity(0.12),
                in: .rect(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
        }
    }
}
