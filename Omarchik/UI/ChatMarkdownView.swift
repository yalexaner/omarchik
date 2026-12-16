import SwiftUI
import UIKit

struct ChatMarkdownView: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(ChatMarkdownBlock.parse(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let value):
                    ChatProseView(prose: value)
                case .code(let value, let language):
                    ChatCodeBlock(code: value, language: language)
                }
            }
        }
    }
}

private struct ChatProseView: View {
    let prose: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(ChatMarkdownElement.parse(prose).enumerated()), id: \.offset) { _, element in
                switch element {
                case .heading(let level, let text):
                    Text(ChatMarkdownInline.attributed(text))
                        .font(headingFont(for: level))
                        .textSelection(.enabled)
                        .padding(.top, level <= 2 ? 4 : 2)
                case .listItem(_, let marker, let indent, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(marker)
                            .foregroundStyle(.secondary)
                        Text(ChatMarkdownInline.attributed(text))
                            .textSelection(.enabled)
                    }
                    .padding(.leading, CGFloat(min(indent, 4) * 14))
                case .blockquote(let text):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(.separator)
                            .frame(width: 3)
                        Text(ChatMarkdownInline.attributed(text))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                case .horizontalRule:
                    Divider().padding(.vertical, 4)
                case .paragraph(let text):
                    Text(ChatMarkdownInline.attributed(text))
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: .title2.bold()
        case 2: .title3.bold()
        case 3: .headline
        default: .subheadline.bold()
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

    var body: some View {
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
                Text(verbatim: code)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .textSelection(.enabled)
                    .padding(.bottom, 4)
            }
        }
        .padding(10)
        .background(.quaternary, in: .rect(cornerRadius: 10))
        .onChange(of: code) { _, _ in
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
