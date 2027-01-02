import SwiftUI

struct AssistantTurnView: View {
    let turn: AssistantTurn
    var isConnected = true
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?
    var onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void = { $0() }
    let uiState: ChatTranscriptUIState

    private var liveExpanded: Bool { uiState.isLiveExpanded(turnID: turn.id) }
    private var completedExpanded: Bool { uiState.isCompletedExpanded(turnID: turn.id) }

    var body: some View {
        let images = ChatMessageParts(
            turn.finalMessage?.content ?? [],
            messageID: turn.finalMessage?.id, resolveRemoteID: turn.messageID(forRemoteImage:)
        ).images
        let prose = proseBlocks
        let stripKey = ChatTranscriptUIState.scopedKey(rowID: turn.id, child: "final-images")
        VStack(alignment: .leading, spacing: 10) {
            activityContent
            VStack(alignment: .leading, spacing: 4) {
                ChatImageStripView(
                    images: images, isConnected: isConnected, loadImage: loadImage,
                    onOpenImage: onOpenImage, stateKey: stripKey, uiState: uiState
                )
                let streamContext = AssistantTurnPresentation.streamContext(for: turn)
                let isLiveTransition = turn.liveState != nil || uiState.wasLiveTurn(id: turn.id)
                ForEach(prose.indices, id: \.self) { index in
                    let mdKey = ChatTranscriptUIState.scopedKey(rowID: turn.id, child: "prose-\(index)")
                    ChatMarkdownView(
                        text: prose[index], stateKey: mdKey, uiState: uiState,
                        streamContext: index == 0 ? streamContext : nil,
                        suppressRawFallback: isLiveTransition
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
            let canExpand = AssistantTurnPresentation.canExpandLive(turn, live: live)
            VStack(alignment: .leading, spacing: 0) {
                liveActivityHeader(live, canExpand: canExpand)
                CollapsibleDisclosure(isExpanded: liveExpanded && canExpand, topSpacing: 10) {
                    TurnWorkTrailView(
                        rowID: turn.id, steps: turn.workSteps,
                        liveActivity: AssistantTurnPresentation.visibleLiveActivity(in: live),
                        liveRetainedSteps: live.liveRetainedSteps,
                        isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage,
                        onAnimatedRowResize: onAnimatedRowResize, uiState: uiState
                    )
                }
            }
        } else if let summary = turn.summaryLabel {
            VStack(alignment: .leading, spacing: 0) {
                completedDisclosureHeader(summary)
                CollapsibleDisclosure(isExpanded: completedExpanded, topSpacing: 10) {
                    TurnWorkTrailView(
                        rowID: turn.id, steps: turn.workSteps, liveActivity: [],
                        isConnected: isConnected, loadImage: loadImage, onOpenImage: onOpenImage,
                        onAnimatedRowResize: onAnimatedRowResize, uiState: uiState
                    )
                }
            }
        }
    }

    private var proseBlocks: [String] {
        if let live = turn.liveState, live.isActive { return live.text.isEmpty ? [] : [live.text] }
        return AssistantTurnPresentation.terminalProse(for: turn)
    }

    @ViewBuilder
    private func liveActivityHeader(_ live: LiveTurnState, canExpand: Bool) -> some View {
        if canExpand {
            Button {
                onAnimatedRowResize {
                    uiState.toggleLiveExpanded(turnID: turn.id)
                }
            } label: {
                liveHeaderLabel(live, canExpand: true)
            }
            .buttonStyle(.plain)
        } else {
            liveHeaderLabel(live, canExpand: false)
        }
    }

    private func liveHeaderLabel(_ live: LiveTurnState, canExpand: Bool) -> some View {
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
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }

    private func completedDisclosureHeader(_ summary: String) -> some View {
        Button {
            onAnimatedRowResize {
                uiState.toggleCompletedExpanded(turnID: turn.id)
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
                                let mdKey =
                                    rowID.isEmpty
                                    ? nil
                                    : ChatTranscriptUIState.scopedKey(
                                        rowID: rowID, child: "standalone-thinking-\(offset)"
                                    )
                                ChatMarkdownView(
                                    text: trimmed, stateKey: mdKey, uiState: uiState, typography: .workTrail
                                )
                            }
                        case .tool(let kind, let callID, let name, let detail):
                            let toolKey = ChatTurnWorkKeys.toolKey(
                                rowID: rowID, kind: kind, callID: callID, name: name, fallback: "standalone-\(offset)"
                            )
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
