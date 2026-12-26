import SwiftUI
import UIKit

struct UserMessageView: View {
    let message: ChatMessage
    var isConnected = true
    var loadImage: ChatImageFetch?
    var onOpenImage: ((PresentedChatImage) -> Void)?
    var onSelectText: ((String) -> Void)?
    var onAnimatedRowResize: (@escaping @MainActor () -> Void) -> Void = { $0() }
    var onUserBubbleResize: ((UserBubbleResizeRequest) -> Void)?
    var rowID = ""
    var uiState: ChatTranscriptUIState?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var localExpanded = false
    @State private var clampedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    @State private var rowWidth: CGFloat = 0
    @State private var imageStripHeight: CGFloat = 0
    @State private var toggleState = UserBubbleToggleState()

    private var isExpanded: Bool {
        if !rowID.isEmpty, let uiState { return uiState.isUserBubbleExpanded(rowID: rowID) }
        return localExpanded
    }

    private var hasMeasuredHeights: Bool { clampedHeight > 0 && fullHeight > 0 }
    private var isTruncated: Bool { hasMeasuredHeights && fullHeight > clampedHeight + 1 }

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
        let textBubbleTopOffset = parts.images.isEmpty || imageStripHeight <= 0 ? 0 : imageStripHeight + 4

        HStack {
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 4) {
                if !parts.images.isEmpty {
                    ChatImageStripView(
                        images: parts.images, isConnected: isConnected, loadImage: loadImage,
                        onOpenImage: onOpenImage, stateKey: stripKey, uiState: uiState
                    )
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: { height in
                        if abs(imageStripHeight - height) >= 0.5 { imageStripHeight = height }
                    }
                }
                if !consolidatedText.isEmpty {
                    userTextBubble(consolidatedText, maxWidth: bubbleMaxWidth, topOffset: textBubbleTopOffset)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: { width in
            if abs(rowWidth - width) >= 0.5 { rowWidth = width }
        }
        .onChange(of: rowID) { _, _ in resetTransientResizeState() }
        .onChange(of: reduceMotion) { _, enabled in if enabled { resetTransientResizeState() } }
        .onDisappear { resetTransientResizeState() }
    }

    private func userTextBubble(_ text: String, maxWidth: CGFloat, topOffset: CGFloat) -> some View {
        let collapsible = isTruncated || isExpanded
        return userBubbleContent(text, maxWidth: maxWidth, collapsible: collapsible)
            .simultaneousGesture(
                TapGesture().onEnded { toggleExpanded(topOffset: topOffset) }, isEnabled: collapsible
            )
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(collapsible ? .isButton : [])
            .accessibilityHint(collapsible ? (isExpanded ? "Double tap to collapse" : "Double tap to expand") : "")
            .accessibilityActions {
                if collapsible { Button(isExpanded ? "Collapse" : "Expand") { toggleExpanded(topOffset: topOffset) } }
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

    private func userBubbleContent(_ text: String, maxWidth: CGFloat, collapsible: Bool) -> some View {
        let textMaxWidth = max(1, maxWidth - 28)
        let useClippedFullText = hasMeasuredHeights && (isExpanded || toggleState.isCollapsing)
        let clippedHeight: CGFloat? =
            hasMeasuredHeights && (collapsible || toggleState.isCollapsing)
            ? (isExpanded ? fullHeight : clampedHeight) : nil

        return VStack(alignment: .trailing, spacing: 4) {
            Text(text)
                .lineLimit(useClippedFullText || isExpanded ? nil : 4)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .transaction { $0.animation = nil }
                .frame(height: clippedHeight, alignment: .topLeading)
                .clipped()
                .background(alignment: .topLeading) { bubbleHeightProbes(text: text, width: textMaxWidth) }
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
        .clipShape(.rect(cornerRadius: 22, style: .continuous))
        .contentShape(.rect(cornerRadius: 22, style: .continuous))
    }

    private func bubbleHeightProbes(text: String, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            heightProbe(text: text, lineLimit: 4, width: width) { height in
                if abs(clampedHeight - height) >= 0.5 { clampedHeight = height }
            }
            heightProbe(text: text, lineLimit: nil, width: width) { height in
                if abs(fullHeight - height) >= 0.5 { fullHeight = height }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func heightProbe(
        text: String, lineLimit: Int?, width: CGFloat, onMeasure: @escaping (CGFloat) -> Void
    ) -> some View {
        Text(text)
            .lineLimit(lineLimit)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width, alignment: .leading)
            .hidden()
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: { height in
                if height > 0 { onMeasure(height) }
            }
    }

    private func resetTransientResizeState() {
        toggleState.reset()
    }

    private func toggleExpanded(topOffset: CGFloat) {
        let expanding = !isExpanded
        let token = toggleState.nextToken()
        let request = UserBubbleResizeRequest(
            isExpanding: expanding,
            textBubbleTopOffset: topOffset,
            mutate: { animated in
                toggleState.applyMutation(isExpanding: expanding, animated: animated, reduceMotion: reduceMotion)
                if !rowID.isEmpty, let uiState {
                    uiState.toggleUserBubbleExpanded(rowID: rowID)
                } else {
                    localExpanded.toggle()
                }
            },
            onComplete: {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { _ = toggleState.complete(token: token) }
            }
        )
        if let onUserBubbleResize {
            onUserBubbleResize(request)
        } else {
            onAnimatedRowResize { request.runImmediate() }
        }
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
