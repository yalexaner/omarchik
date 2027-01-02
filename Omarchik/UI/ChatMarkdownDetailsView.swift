import SwiftUI

enum ChatMarkdownTypography: Equatable, Sendable {
    case standard
    case workTrail

    func headingFont(_ level: Int) -> Font {
        switch self {
        case .standard:
            switch level {
            case 1: .title2.bold()
            case 2: .title3.bold()
            case 3: .headline
            default: .subheadline.bold()
            }
        case .workTrail:
            switch level {
            case 1, 2: .subheadline.weight(.semibold)
            default: .footnote.weight(.semibold)
            }
        }
    }

    func tableCellFont(header: Bool) -> Font {
        switch self {
        case .standard:
            header ? .subheadline.weight(.semibold) : .subheadline
        case .workTrail:
            header ? .footnote.weight(.semibold) : .footnote
        }
    }

    var codeFont: Font {
        switch self {
        case .standard: .system(.callout, design: .monospaced)
        case .workTrail: .system(.caption, design: .monospaced)
        }
    }

    var detailsSummaryFont: Font {
        switch self {
        case .standard: .subheadline.weight(.medium)
        case .workTrail: .footnote.weight(.medium)
        }
    }
}

struct ChatMarkdownTypographyModifier: ViewModifier {
    let typography: ChatMarkdownTypography

    @ViewBuilder
    func body(content: Content) -> some View {
        switch typography {
        case .standard:
            content
        case .workTrail:
            content
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

enum ChatMarkdownDetailsKey {
    nonisolated static func make(
        presentationKey: String,
        elementID: ChatMarkdownElement.ElementID,
        ancestryPath: String,
        siblingIndex: Int
    ) -> String {
        let identity: String
        if let start = elementID.start {
            identity = "loc:\(start.line):\(start.column)"
        } else {
            let fallback = elementID.fallback.map(String.init) ?? "nil"
            let path = ancestryPath.isEmpty ? "\(siblingIndex)" : "\(ancestryPath).\(siblingIndex)"
            identity = "path:\(path):fb:\(fallback)"
        }
        return "\(presentationKey)\u{1F}details:\(identity)"
    }
}

struct ChatMarkdownDetailsView: View {
    let summary: AttributedString
    let defaultOpen: Bool
    let isClosed: Bool
    let blocks: [ChatMarkdownElement]
    let detailsKey: String?
    var uiState: ChatTranscriptUIState?
    let presentation: ChatMarkdownPresentation
    let presentationStateKey: String?
    let ancestryPath: String
    var typography: ChatMarkdownTypography = .standard
    var isLive = false
    var allowsStreamingReveal = true
    var resetToken = 0
    @State private var localExpanded: Bool?

    private var defaultExpanded: Bool {
        defaultOpen || (!isClosed && !isLive)
    }

    private var isExpanded: Bool {
        if let detailsKey, let uiState {
            return uiState.isDetailsExpanded(key: detailsKey, defaultExpanded: defaultExpanded)
        }
        return localExpanded ?? defaultExpanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10, alignment: .center)
                    Text(summary)
                        .font(typography.detailsSummaryFont)
                        .multilineTextAlignment(.leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded, !blocks.isEmpty {
                ChatMarkdownElements(
                    elements: blocks,
                    uiState: uiState,
                    presentation: presentation,
                    stateKey: presentationStateKey,
                    ancestryPath: ancestryPath,
                    typography: typography,
                    isLive: isLive,
                    allowsStreamingReveal: allowsStreamingReveal,
                    resetToken: resetToken,
                    isTopLevel: false
                )
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(.separator)
                        .frame(width: 2)
                        .padding(.leading, 4)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func toggle() {
        if let detailsKey, let uiState {
            uiState.toggleDetailsExpanded(key: detailsKey, defaultExpanded: defaultExpanded)
        } else {
            localExpanded = !isExpanded
        }
    }
}
