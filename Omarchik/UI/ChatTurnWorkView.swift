import SwiftUI

struct TurnWorkTrailView: View {
    let steps: [TurnStep]
    let liveActivity: [ChatBlock]
    let isConnected: Bool
    let loadImage: ((String, String, GatewayImageVariant) async throws -> Data)?
    let onOpenImage: ((PresentedChatImage) -> Void)?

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
                        step: step, isConnected: isConnected,
                        loadImage: loadImage, onOpenImage: onOpenImage
                    )
                }
                ForEach(Array(visibleLiveActivity.enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .thinking(let text):
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            Text(trimmed)
                                .font(.callout.italic())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    case .tool(let kind, _, let name, let detail):
                        ExpandableToolRow(kind: kind, name: name, detail: detail)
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
    let step: TurnStep
    let isConnected: Bool
    let loadImage: ((String, String, GatewayImageVariant) async throws -> Data)?
    let onOpenImage: ((PresentedChatImage) -> Void)?

    var body: some View {
        switch step {
        case .thinking(_, let text):
            Text(text)
                .font(.callout.italic())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        case .narration(_, let text):
            ChatMarkdownView(text: text)
                .font(.callout)
                .foregroundStyle(.secondary)
        case .tool(_, let kind, _, let name, let detail):
            ExpandableToolRow(kind: kind, name: name, detail: detail)
        case .image(_, let messageID, let block):
            ChatImageBlockView(
                block: block, messageID: messageID, isConnected: isConnected,
                loadImage: loadImage, onOpenImage: onOpenImage
            )
        }
    }
}

struct ExpandableToolRow: View {
    let kind: ToolBlockKind
    let name: String
    let detail: String?
    @State private var expanded = false

    private var iconName: String {
        kind == .call ? "wrench" : "checkmark.circle"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let detail, !detail.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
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
