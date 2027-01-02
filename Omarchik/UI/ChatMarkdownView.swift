import HighlightSwift
import SwiftUI
import UIKit

struct ChatMarkdownView: View {
    private struct SubmissionKey: Equatable {
        let presentationID: ObjectIdentifier
        let source: ChatMarkdownSource
        let context: ChatMarkdownStreamContext?
    }

    let text: String
    var stateKey: String?
    var uiState: ChatTranscriptUIState?
    var streamContext: ChatMarkdownStreamContext?
    var suppressRawFallback = false
    var typography: ChatMarkdownTypography = .standard
    var allowsStreamingReveal = true
    @State private var localPresentation = ChatMarkdownPresentation()
    @State private var mountedKey: String?
    @State private var mountedPresentation: ChatMarkdownPresentation?

    private var presentation: ChatMarkdownPresentation {
        if let stateKey, let uiState {
            let current = uiState.markdownPresentation(for: stateKey)
            if mountedKey == stateKey, let mountedPresentation, mountedPresentation === current {
                return mountedPresentation
            }
            return current
        }
        return localPresentation
    }

    var body: some View {
        let source = ChatMarkdownSource(text: text)
        let activePresentation = presentation
        let isLive = streamContext?.isLive ?? false
        let elements = activePresentation.elements(for: source, context: streamContext)
        let submission = SubmissionKey(
            presentationID: ObjectIdentifier(activePresentation), source: source, context: streamContext
        )
        VStack(alignment: .leading, spacing: 0) {
            if let elements {
                ChatMarkdownElements(
                    elements: elements, uiState: uiState, presentation: activePresentation,
                    stateKey: stateKey, ancestryPath: "", typography: typography, isLive: isLive,
                    allowsStreamingReveal: allowsStreamingReveal, resetToken: activePresentation.resetToken,
                    isTopLevel: true
                )
            } else if !text.isEmpty, !isLive, !suppressRawFallback {
                Text(verbatim: text).textSelection(.enabled)
            }
        }
        .modifier(ChatMarkdownTypographyModifier(typography: typography))
        .onAppear { mount(source: source, context: streamContext) }
        .onChange(of: stateKey) { _, _ in mount(source: source, context: streamContext) }
        .onChange(of: submission) { _, next in
            let current = presentation
            if stateKey != nil, uiState != nil, mountedPresentation !== current {
                mount(source: next.source, context: next.context)
            } else {
                current.submit(next.source, context: next.context)
            }
        }
        .onDisappear { unmount() }
    }

    private func mount(source: ChatMarkdownSource, context: ChatMarkdownStreamContext?) {
        if let previousKey = mountedKey, previousKey != stateKey {
            if let previous = mountedPresentation {
                uiState?.releaseMarkdownPresentation(for: previousKey, matching: previous)
            }
            mountedKey = nil
            mountedPresentation = nil
        }
        if let stateKey, let uiState {
            let existing = uiState.markdownPresentation(for: stateKey)
            let active: ChatMarkdownPresentation
            if mountedKey == stateKey, let mountedPresentation, mountedPresentation === existing {
                active = mountedPresentation
            } else {
                if let previousKey = mountedKey, let previous = mountedPresentation {
                    uiState.releaseMarkdownPresentation(for: previousKey, matching: previous)
                }
                active = uiState.retainMarkdownPresentation(for: stateKey)
                mountedKey = stateKey
                mountedPresentation = active
            }
            active.submit(source, context: context)
        } else {
            localPresentation.submit(source, context: context)
        }
    }

    private func unmount() {
        if let key = mountedKey, let mounted = mountedPresentation {
            uiState?.releaseMarkdownPresentation(for: key, matching: mounted)
            mountedKey = nil
            mountedPresentation = nil
        } else if stateKey == nil || uiState == nil {
            localPresentation.cancelPendingWork()
        }
    }
}

struct ChatMarkdownElements: View {
    let elements: [ChatMarkdownElement]
    var uiState: ChatTranscriptUIState?
    let presentation: ChatMarkdownPresentation
    var stateKey: String?
    var ancestryPath = ""
    var typography: ChatMarkdownTypography = .standard
    var isLive = false
    var allowsStreamingReveal = true
    var resetToken = 0
    var isTopLevel = false

    var body: some View {
        let lastIndex = elements.indices.last
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(elements.enumerated()), id: \.element.id) { index, element in
                let isActiveTrailing = isTopLevel && isLive && allowsStreamingReveal && index == lastIndex
                ChatMarkdownElementView(
                    element: element, uiState: uiState, presentation: presentation,
                    stateKey: stateKey, ancestryPath: ancestryPath, siblingIndex: index,
                    typography: typography, isLive: isLive, allowsStreamingReveal: allowsStreamingReveal,
                    isActiveTrailing: isActiveTrailing, resetToken: resetToken
                )
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ChatMarkdownElementView: View {
    let element: ChatMarkdownElement
    var uiState: ChatTranscriptUIState?
    let presentation: ChatMarkdownPresentation
    var stateKey: String?
    var ancestryPath = ""
    var siblingIndex = 0
    var typography: ChatMarkdownTypography = .standard
    var isLive = false
    var allowsStreamingReveal = true
    var isActiveTrailing = false
    var resetToken = 0

    private var childPath: String {
        ancestryPath.isEmpty ? "\(siblingIndex)" : "\(ancestryPath).\(siblingIndex)"
    }

    var body: some View {
        switch element.kind {
        case .paragraph(let value):
            if isActiveTrailing {
                StreamingRevealText(
                    blockID: element.id, text: value, isLive: isLive,
                    resetToken: resetToken, presentation: presentation
                )
            } else {
                Text(value).textSelection(.enabled)
            }
        case .heading(let level, let value):
            Text(value)
                .font(typography.headingFont(level))
                .textSelection(.enabled)
                .padding(.top, level <= 2 ? 4 : 2)
        case .quote(let elements):
            ChatMarkdownElements(
                elements: elements, uiState: uiState, presentation: presentation,
                stateKey: stateKey, ancestryPath: childPath, typography: typography,
                isLive: isLive, allowsStreamingReveal: allowsStreamingReveal, resetToken: resetToken
            )
            .foregroundStyle(.secondary)
            .padding(.leading, 12)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5).fill(.separator).frame(width: 3)
            }
        case .list(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.element.id) { itemIndex, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        listMarker(item).foregroundStyle(.secondary)
                        ChatMarkdownElements(
                            elements: item.blocks, uiState: uiState, presentation: presentation,
                            stateKey: stateKey, ancestryPath: "\(childPath).\(itemIndex)",
                            typography: typography, isLive: isLive,
                            allowsStreamingReveal: allowsStreamingReveal, resetToken: resetToken
                        )
                    }
                }
            }
        case .rule:
            Divider().padding(.vertical, 4)
        case .code(let code, let language):
            ChatCodeBlock(
                code: code, language: language, uiState: uiState,
                isHighlightEligible: !isLive || element.isClosedFence, typography: typography
            )
        case .table(let table):
            ChatMarkdownTableView(table: table, typography: typography)
        case .details(let summary, let defaultOpen, let isClosed, let blocks):
            let detailsKey = stateKey.map {
                ChatMarkdownDetailsKey.make(
                    presentationKey: $0, elementID: element.id,
                    ancestryPath: ancestryPath, siblingIndex: siblingIndex
                )
            }
            ChatMarkdownDetailsView(
                summary: summary, defaultOpen: defaultOpen, isClosed: isClosed, blocks: blocks,
                detailsKey: detailsKey, uiState: uiState, presentation: presentation,
                presentationStateKey: stateKey, ancestryPath: childPath, typography: typography,
                isLive: isLive, allowsStreamingReveal: allowsStreamingReveal, resetToken: resetToken
            )
        }
    }

    @ViewBuilder private func listMarker(_ item: ChatMarkdownElement.Item) -> some View {
        HStack(spacing: 4) {
            if let marker = item.visibleMarker { Text(marker).monospacedDigit() }
            if let checked = item.checked {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .accessibilityLabel(checked ? "Completed" : "Incomplete")
            }
        }
    }
}

struct CodeCopyState: Equatable, Sendable {
    private(set) var copied = false
    private(set) var nonce = 0

    @discardableResult
    mutating func markCopied() -> Int {
        copied = true
        nonce += 1
        return nonce
    }

    mutating func invalidateForCodeChange() {
        copied = false
        nonce += 1
    }

    mutating func expire(nonce expected: Int) {
        guard nonce == expected else { return }
        copied = false
    }
}

struct ChatCodeBlock: View {
    private struct HighlightTaskKey: Equatable {
        let request: ChatCodeHighlightRequest
        let eligible: Bool
    }

    let code: String
    let language: String
    var uiState: ChatTranscriptUIState?
    var isHighlightEligible = true
    var typography: ChatMarkdownTypography = .standard
    @State private var copyState = CodeCopyState()
    @State private var highlighted: (request: ChatCodeHighlightRequest, text: AttributedString)?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let request = ChatCodeHighlightRequest(
            source: ChatMarkdownSource(text: code), language: language, isDark: colorScheme == .dark
        )
        let cached = isHighlightEligible ? uiState?.cachedHighlight(for: request) : nil
        let displayed =
            cached
            ?? (isHighlightEligible && highlighted?.request == request ? highlighted?.text : nil)
            ?? AttributedString(code)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(language.isEmpty ? "Code" : language)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    UIPasteboard.general.string = code
                    copyState.markCopied()
                } label: {
                    Label(
                        copyState.copied ? "Copied" : "Copy Code",
                        systemImage: copyState.copied ? "checkmark" : "document.on.document"
                    )
                }
                .buttonStyle(.borderless)
            }
            .font(.caption)
            ScrollView(.horizontal) {
                Text(displayed)
                    .font(typography.codeFont)
                    .fixedSize(horizontal: true, vertical: false)
                    .textSelection(.enabled)
                    .padding(.bottom, 4)
            }
            .horizontalOverflowCue()
        }
        .padding(10)
        .background(.quaternary, in: .rect(cornerRadius: 10))
        .task(id: HighlightTaskKey(request: request, eligible: isHighlightEligible)) {
            guard isHighlightEligible else {
                highlighted = nil
                return
            }
            if let cached = uiState?.cachedHighlight(for: request) {
                highlighted = (request, cached)
                return
            }
            let result = await ChatCodeHighlighter.render(request)
            guard !Task.isCancelled else { return }
            if let result {
                uiState?.storeHighlight(result, for: request)
                highlighted = (request, result)
            } else {
                highlighted = nil
            }
        }
        .onChange(of: request.source) { _, _ in
            copyState.invalidateForCodeChange()
        }
        .task(id: copyState.nonce) {
            let expected = copyState.nonce
            guard copyState.copied else { return }
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            copyState.expire(nonce: expected)
        }
    }
}

struct ChatCodeHighlightRequest: Hashable, Equatable, Sendable {
    let source: ChatMarkdownSource
    let language: String
    let isDark: Bool
}

enum ChatCodeHighlighter {
    private static let highlighter = Highlight()

    static func render(_ request: ChatCodeHighlightRequest) async -> AttributedString? {
        let code = request.source.text
        guard !code.isEmpty, !request.language.isEmpty else { return nil }
        let colors: HighlightColors = request.isDark ? .dark(.xcode) : .light(.xcode)
        let result = try? await highlighter.request(
            code, mode: .languageAliasIgnoreIllegal(request.language.lowercased()), colors: colors
        )
        guard let result, !result.isUndefined, !Task.isCancelled,
            String(result.attributedText.characters).utf8.elementsEqual(code.utf8)
        else { return nil }
        return result.attributedText
    }
}
