import HighlightSwift
import SwiftUI
import UIKit

struct ChatMarkdownView: View {
    let text: String
    @State private var presentation = ChatMarkdownPresentation()

    var body: some View {
        let source = ChatMarkdownSource(text: text)
        let elements = presentation.elements(for: source)
        Group {
            if let elements {
                ChatMarkdownElements(elements: elements)
            } else if !text.isEmpty {
                Text(verbatim: text).textSelection(.enabled)
            }
        }
        .onAppear { presentation.submit(source) }
        .onChange(of: source) { _, value in presentation.submit(value) }
        .onDisappear { presentation.cancel() }
    }
}

private struct ChatMarkdownElements: View {
    let elements: [ChatMarkdownElement]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(elements) { ChatMarkdownElementView(element: $0) }
        }
    }
}

private struct ChatMarkdownElementView: View {
    let element: ChatMarkdownElement

    var body: some View {
        switch element.kind {
        case .paragraph(let value):
            Text(value).textSelection(.enabled)
        case .heading(let level, let value):
            Text(value)
                .font(headingFont(level))
                .textSelection(.enabled)
                .padding(.top, level <= 2 ? 4 : 2)
        case .quote(let elements):
            ChatMarkdownElements(elements: elements)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5).fill(.separator).frame(width: 3)
                }
        case .list(let items):
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    listMarker(item).foregroundStyle(.secondary)
                    ChatMarkdownElements(elements: item.blocks)
                }
            }
        case .rule:
            Divider().padding(.vertical, 4)
        case .code(let code, let language):
            ChatCodeBlock(code: code, language: language)
        case .table(let table):
            ChatMarkdownTableView(table: table)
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

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .title2.bold()
        case 2: .title3.bold()
        case 3: .headline
        default: .subheadline.bold()
        }
    }
}

private struct ChatMarkdownTableView: View {
    let table: ChatMarkdownTable

    var body: some View {
        ScrollView(.horizontal) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                row(table.header, header: true)
                ForEach(table.rows) { entry in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    row(entry, header: false)
                }
            }
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 8))
            .clipShape(.rect(cornerRadius: 8))
            .padding(.bottom, 4)
        }
    }

    private func row(_ row: ChatMarkdownTable.Row, header: Bool) -> some View {
        GridRow {
            ForEach(row.cells) { cell in
                Text(cell.text)
                    .font(header ? .subheadline.weight(.semibold) : .subheadline)
                    .fixedSize(horizontal: true, vertical: false)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .gridColumnAlignment(alignment(cell.alignment))
            }
        }
        .background(header ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
    }

    private func alignment(_ value: ChatMarkdownTable.Alignment) -> HorizontalAlignment {
        switch value {
        case .left: .leading
        case .center: .center
        case .right: .trailing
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
    let code: String
    let language: String
    @State private var copyState = CodeCopyState()
    @State private var highlighted: (request: ChatCodeHighlightRequest, text: AttributedString)?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let request = ChatCodeHighlightRequest(
            source: ChatMarkdownSource(text: code), language: language, isDark: colorScheme == .dark
        )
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
                Text(
                    highlighted?.request == request
                        ? highlighted?.text ?? AttributedString(code) : AttributedString(code)
                )
                .font(.system(.callout, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
                .textSelection(.enabled)
                .padding(.bottom, 4)
            }
        }
        .padding(10)
        .background(.quaternary, in: .rect(cornerRadius: 10))
        .task(id: request) {
            let result = await ChatCodeHighlighter.render(request)
            guard !Task.isCancelled else { return }
            highlighted = result.map { (request, $0) }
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

struct ChatCodeHighlightRequest: Equatable, Sendable {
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
