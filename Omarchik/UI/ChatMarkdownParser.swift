import Foundation

enum ChatMarkdownBlock: Equatable, Sendable {
    case prose(String)
    case code(String, language: String)

    private struct Fence {
        let marker: Character
        let count: Int
        let indentation: Int
        let info: Substring

        init?(_ line: Substring) {
            let leading = line.prefix(while: { $0 == " " }).count
            let trimmed = line.dropFirst(leading)
            guard leading <= 3, let first = trimmed.first, first == "`" || first == "~" else { return nil }
            let run = trimmed.prefix(while: { $0 == first }).count
            guard run >= 3 else { return nil }
            marker = first
            count = run
            indentation = leading
            info = trimmed.dropFirst(run)
        }

        func closes(_ opening: Fence) -> Bool {
            marker == opening.marker && count >= opening.count && info.allSatisfy(\.isWhitespace)
        }
    }

    static func parse(_ text: String) -> [Self] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var blocks: [Self] = []
        var buffer: [Substring] = []
        var opening: Fence?
        for line in lines {
            if let current = opening {
                if let fence = Fence(line), fence.closes(current) {
                    blocks.append(code(buffer, fence: current))
                    opening = nil
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    let leading = line.prefix(while: { $0 == " " }).count
                    buffer.append(line.dropFirst(min(current.indentation, leading)))
                }
            } else if let fence = Fence(line), fence.marker != "`" || !fence.info.contains("`") {
                if let prose = prose(buffer) { blocks.append(prose) }
                opening = fence
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.append(line)
            }
        }
        if let opening {
            blocks.append(code(buffer, fence: opening))
        } else if let prose = prose(buffer) {
            blocks.append(prose)
        }
        return blocks
    }

    private static func prose(_ lines: [Substring]) -> Self? {
        let value = lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
        return value.isEmpty ? nil : .prose(value)
    }

    private static func code(_ lines: [Substring], fence: Fence) -> Self {
        let language = fence.info.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return .code(lines.joined(separator: "\n"), language: language)
    }
}

enum ChatMarkdownElement: Equatable, Sendable {
    case heading(level: Int, text: String)
    case listItem(ordered: Bool, marker: String, indent: Int, text: String)
    case blockquote(String)
    case horizontalRule
    case paragraph(String)

    static func parse(_ prose: String) -> [Self] {
        let normalized = prose.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var elements: [Self] = []
        var paragraphBuffer: [Substring] = []
        var quoteBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty { elements.append(.paragraph(joined)) }
            paragraphBuffer.removeAll(keepingCapacity: true)
        }

        func flushQuote() {
            guard !quoteBuffer.isEmpty else { return }
            elements.append(.blockquote(quoteBuffer.joined(separator: "\n")))
            quoteBuffer.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if line.allSatisfy(\.isWhitespace) {
                flushParagraph()
                flushQuote()
            } else if let quote = parseBlockquote(line) {
                flushParagraph()
                quoteBuffer.append(quote)
            } else if isHorizontalRule(line) {
                flushParagraph()
                flushQuote()
                elements.append(.horizontalRule)
            } else if let heading = parseHeading(line) {
                flushParagraph()
                flushQuote()
                elements.append(heading)
            } else if let list = parseListItem(line) {
                flushParagraph()
                flushQuote()
                elements.append(list)
            } else {
                flushQuote()
                paragraphBuffer.append(line)
            }
        }
        flushParagraph()
        flushQuote()
        return elements
    }

    private static func parseHeading(_ line: Substring) -> Self? {
        let trimmed = line.drop(while: { $0 == " " })
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let after = trimmed.dropFirst(hashes)
        guard after.first == " " else { return nil }
        let text = after.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return .heading(level: hashes, text: text)
    }

    private static func parseBlockquote(_ line: Substring) -> String? {
        let trimmed = line.drop(while: { $0 == " " })
        guard trimmed.first == ">" else { return nil }
        let rest = trimmed.dropFirst()
        return String(rest.first == " " ? rest.dropFirst() : rest)
    }

    private static func isHorizontalRule(_ line: Substring) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let marker = compact.first, marker == "-" || marker == "*" || marker == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == marker }
    }

    private static func parseListItem(_ line: Substring) -> Self? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        let indent = leadingSpaces / 2
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        let isBullet = trimmed.first.map { $0 == "-" || $0 == "*" || $0 == "+" } == true
        if isBullet, trimmed.dropFirst().first == " " {
            let text = String(trimmed.dropFirst(2))
            return .listItem(ordered: false, marker: "•", indent: indent, text: text)
        }
        let digits = trimmed.prefix(while: { $0.isASCII && $0.isNumber })
        let afterDigits = trimmed.dropFirst(digits.count)
        let punct = afterDigits.first
        if !digits.isEmpty, punct == "." || punct == ")", afterDigits.dropFirst().first == " " {
            let text = String(afterDigits.dropFirst(2))
            return .listItem(ordered: true, marker: "\(digits)\(punct ?? ".")", indent: indent, text: text)
        }
        return nil
    }
}

enum ChatMarkdownInline {
    static func attributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
