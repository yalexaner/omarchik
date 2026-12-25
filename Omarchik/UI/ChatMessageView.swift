import SwiftUI
import UIKit

struct UserMessageView: View {
    let message: ChatMessage
    var isConnected = true
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?
    var onSelectText: ((String) -> Void)?
    var onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void = { $0() }
    var rowID = ""
    var uiState: ChatTranscriptUIState?

    @State private var localExpanded = false
    @State private var isTruncated = false
    @State private var clampedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    @State private var rowWidth: CGFloat = 0

    private var isExpanded: Bool {
        if !rowID.isEmpty, let uiState { return uiState.isUserBubbleExpanded(rowID: rowID) }
        return localExpanded
    }

    var body: some View {
        let parts = ChatMessageParts(message.content, messageID: message.id)
        let stripKey = rowID.isEmpty ? nil : ChatTranscriptUIState.scopedKey(rowID: rowID, child: "user-images")
        let consolidatedText = parts.otherBlocks.compactMap { block -> String? in
            if case .text(let value) = block, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
            return nil
        }.joined(separator: "\n\n")
        let bubbleMaxWidth = rowWidth > 0 ? rowWidth * 0.75 : 280

        HStack {
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 4) {
                ChatImageStripView(
                    images: parts.images, isConnected: isConnected, loadImage: loadImage,
                    onOpenImage: onOpenImage, stateKey: stripKey, uiState: uiState
                )
                if !consolidatedText.isEmpty {
                    userTextBubble(consolidatedText, maxWidth: bubbleMaxWidth)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: { width in
            if abs(rowWidth - width) >= 0.5 { rowWidth = width }
        }
    }

    @ViewBuilder
    private func userTextBubble(_ text: String, maxWidth: CGFloat) -> some View {
        let collapsible = isTruncated || isExpanded
        let bubble = userBubbleContent(text, collapsible: collapsible)

        Group {
            if collapsible {
                Button {
                    toggleExpanded()
                } label: {
                    bubble
                }
                .buttonStyle(.plain)
                .accessibilityAction(named: isExpanded ? "Collapse" : "Expand") { toggleExpanded() }
                .accessibilityHint(isExpanded ? "Double tap to collapse" : "Double tap to expand")
            } else {
                bubble
            }
        }
        .contentShape(.contextMenuPreview, .rect(cornerRadius: 22, style: .continuous))
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
            if let onSelectText {
                Button("Select Text", systemImage: "text.cursor") { onSelectText(text) }
            }
        }
        .frame(maxWidth: maxWidth, alignment: .trailing)
    }

    private func userBubbleContent(_ text: String, collapsible: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(text)
                .lineLimit(isExpanded ? nil : 4)
                .multilineTextAlignment(.leading)
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: { height in
                    if isExpanded { fullHeight = height } else { clampedHeight = height }
                    updateTruncation()
                }
                .background {
                    Text(text)
                        .lineLimit(isExpanded ? 4 : nil)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.height
                        } action: { height in
                            if isExpanded { clampedHeight = height } else { fullHeight = height }
                            updateTruncation()
                        }
                }
            if collapsible {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.secondary.opacity(0.14), in: .rect(cornerRadius: 22, style: .continuous))
        .contentShape(.rect(cornerRadius: 22, style: .continuous))
    }

    private func updateTruncation() {
        guard clampedHeight > 0, fullHeight > 0 else { return }
        let truncated = fullHeight > clampedHeight + 1
        if isTruncated != truncated { isTruncated = truncated }
    }

    private func toggleExpanded() {
        onAnimatedRowResize {
            if !rowID.isEmpty, let uiState {
                uiState.toggleUserBubbleExpanded(rowID: rowID)
            } else {
                localExpanded.toggle()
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

    static func streamContext(for turn: AssistantTurn) -> ChatMarkdownStreamContext {
        ChatMarkdownStreamContext(
            turnID: turn.id,
            replaceRevision: turn.liveState?.replaceRevision ?? 0,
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
        return live.phase.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

struct AssistantTurnView: View {
    let turn: AssistantTurn
    var isConnected = true
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?
    var onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void = { $0() }
    var uiState: ChatTranscriptUIState?
    @State private var localLiveExpanded = false
    @State private var localCompletedExpanded = false

    private var liveExpanded: Bool {
        uiState?.isLiveExpanded(turnID: turn.id) ?? localLiveExpanded
    }

    private var completedExpanded: Bool {
        uiState?.isCompletedExpanded(turnID: turn.id) ?? localCompletedExpanded
    }

    var body: some View {
        let parts = ChatMessageParts(
            AssistantTurnPresentation.visibleFinalBlocks(in: turn.finalMessage),
            messageID: turn.finalMessage?.id, resolveRemoteID: turn.messageID(forRemoteImage:)
        )
        let prose = prose(from: parts.otherBlocks)
        let stripKey = ChatTranscriptUIState.scopedKey(rowID: turn.id, child: "final-images")
        VStack(alignment: .leading, spacing: 10) {
            activityContent
            VStack(alignment: .leading, spacing: 4) {
                ChatImageStripView(
                    images: parts.images, isConnected: isConnected, loadImage: loadImage,
                    onOpenImage: onOpenImage, stateKey: stripKey, uiState: uiState
                )
                let streamContext = AssistantTurnPresentation.streamContext(for: turn)
                ForEach(prose.indices, id: \.self) { index in
                    let mdKey = ChatTranscriptUIState.scopedKey(rowID: turn.id, child: "prose-\(index)")
                    ChatMarkdownView(
                        text: prose[index], stateKey: mdKey, uiState: uiState,
                        streamContext: index == prose.indices.last ? streamContext : nil
                    )
                }
            }
            if turn.liveState?.isActive != true, AssistantTurnPresentation.isAborted(turn) {
                Text("Stopped")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(turn.notices.enumerated()), id: \.offset) { _, notice in
                OperationalNoticeBanner(message: notice)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var activityContent: some View {
        if let live = turn.liveState, live.isActive {
            liveActivityHeader(live)
            if liveExpanded, AssistantTurnPresentation.canExpandLive(turn, live: live) {
                TurnWorkTrailView(
                    rowID: turn.id, steps: turn.workSteps,
                    liveActivity: AssistantTurnPresentation.visibleLiveActivity(in: live),
                    isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage,
                    onAnimatedRowResize: onAnimatedRowResize, uiState: uiState
                )
            }
        } else if let summary = turn.summaryLabel {
            completedDisclosureHeader(summary)
            if completedExpanded {
                TurnWorkTrailView(
                    rowID: turn.id, steps: turn.workSteps, liveActivity: [],
                    isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage,
                    onAnimatedRowResize: onAnimatedRowResize, uiState: uiState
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
            onAnimatedRowResize {
                if let uiState {
                    uiState.toggleLiveExpanded(turnID: turn.id)
                } else {
                    localLiveExpanded.toggle()
                }
            }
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
            onAnimatedRowResize {
                if let uiState {
                    uiState.toggleCompletedExpanded(turnID: turn.id)
                } else {
                    localCompletedExpanded.toggle()
                }
            }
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
    var onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void = { $0() }
    var rowID = ""
    var uiState: ChatTranscriptUIState?

    var body: some View {
        if message.isOperationalNotice {
            OperationalNoticeBanner(message: message)
        } else {
            let parts = ChatMessageParts(message.content, messageID: message.id)
            let stripKey =
                rowID.isEmpty ? nil : ChatTranscriptUIState.scopedKey(rowID: rowID, child: "standalone-images")
            VStack(alignment: .leading, spacing: 4) {
                ChatImageStripView(
                    images: parts.images, isConnected: isConnected, loadImage: loadImage,
                    onOpenImage: onOpenImage, stateKey: stripKey, uiState: uiState
                )
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(parts.otherBlocks.enumerated()), id: \.offset) { offset, block in
                        switch block {
                        case .text(let text):
                            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                let mdKey =
                                    rowID.isEmpty
                                    ? nil
                                    : ChatTranscriptUIState.scopedKey(rowID: rowID, child: "standalone-text-\(offset)")
                                ChatMarkdownView(text: text, stateKey: mdKey, uiState: uiState)
                            }
                        case .thinking(let text):
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                Text(trimmed).font(.callout.italic()).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        case .tool(let kind, let callID, let name, let detail):
                            let child = "tool-\(kind.rawValue)-\(callID ?? "\(offset)-\(name)")"
                            let toolKey =
                                rowID.isEmpty ? nil : ChatTranscriptUIState.scopedKey(rowID: rowID, child: child)
                            ExpandableToolRow(
                                kind: kind, name: name, detail: detail, stateKey: toolKey,
                                uiState: uiState, onAnimatedRowResize: onAnimatedRowResize
                            )
                        default:
                            EmptyView()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
