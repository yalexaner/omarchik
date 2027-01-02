import Foundation
import Markdown

extension ChatMarkdownElement.ElementID {
    func rebased(byLineOffset lineOffset: Int, firstLineColumnOffset: Int = 0) -> Self {
        guard lineOffset > 0 || firstLineColumnOffset > 0, let start else { return self }
        let column = start.line == 1 ? start.column + firstLineColumnOffset : start.column
        let shifted = SourceLocation(line: start.line + lineOffset, column: column, source: start.source)
        return Self(start: shifted, fallback: fallback)
    }
}

extension ChatMarkdownElement {
    func rebased(byLineOffset lineOffset: Int, firstLineColumnOffset: Int = 0) -> Self {
        guard lineOffset > 0 || firstLineColumnOffset > 0 else { return self }
        let rebasedKind: Kind =
            switch kind {
            case .paragraph, .heading, .rule, .code:
                kind
            case .quote(let children):
                .quote(
                    children.map {
                        $0.rebased(byLineOffset: lineOffset, firstLineColumnOffset: firstLineColumnOffset)
                    }
                )
            case .list(let items):
                .list(
                    items.map { item in
                        Item(
                            id: item.id.rebased(
                                byLineOffset: lineOffset, firstLineColumnOffset: firstLineColumnOffset
                            ),
                            ordinal: item.ordinal,
                            checked: item.checked,
                            blocks: item.blocks.map {
                                $0.rebased(byLineOffset: lineOffset, firstLineColumnOffset: firstLineColumnOffset)
                            }
                        )
                    })
            case .table(let table):
                .table(table.rebased(byLineOffset: lineOffset, firstLineColumnOffset: firstLineColumnOffset))
            case .details(let summary, let defaultOpen, let isClosed, let blocks):
                .details(
                    summary: summary,
                    defaultOpen: defaultOpen,
                    isClosed: isClosed,
                    blocks: blocks.map {
                        $0.rebased(byLineOffset: lineOffset, firstLineColumnOffset: firstLineColumnOffset)
                    }
                )
            }
        return ChatMarkdownElement(
            id: id.rebased(byLineOffset: lineOffset, firstLineColumnOffset: firstLineColumnOffset),
            kind: rebasedKind,
            isClosedFence: isClosedFence
        )
    }
}

extension ChatMarkdownTable {
    func rebased(byLineOffset lineOffset: Int, firstLineColumnOffset: Int = 0) -> Self {
        func rebaseRow(_ row: Row) -> Row {
            Row(
                id: row.id.rebased(byLineOffset: lineOffset, firstLineColumnOffset: firstLineColumnOffset),
                cells: row.cells.map { cell in
                    Cell(
                        id: cell.id.rebased(byLineOffset: lineOffset, firstLineColumnOffset: firstLineColumnOffset),
                        alignment: cell.alignment,
                        text: cell.text
                    )
                }
            )
        }
        return ChatMarkdownTable(header: rebaseRow(header), rows: rows.map(rebaseRow))
    }
}

enum ChatMarkdownFenceClassifier {
    enum ContainerStep: Equatable, Sendable {
        case quote
        case list(indent: Int)
    }

    struct OpeningFence: Equatable, Sendable {
        let char: Character
        let count: Int
        let containers: [ContainerStep]
    }

    static func isClosedFence(codeBlock: CodeBlock, lines: [Substring]) -> Bool {
        guard let range = codeBlock.range else { return true }
        let (startIndex, endIndex) = (range.lowerBound.line - 1, range.upperBound.line - 1)
        guard lines.indices.contains(startIndex), let opening = fenceMarker(in: lines[startIndex]) else { return true }
        guard endIndex > startIndex, lines.indices.contains(endIndex) else { return false }
        return isClosingFence(lines[endIndex], matching: opening)
    }

    private struct LineCursor {
        var rest: Substring
        var column = 0
        var virtualSpaces = 0

        mutating func consumeSpaces(max: Int) -> Int {
            var count = 0
            while count < max {
                if virtualSpaces > 0 {
                    virtualSpaces -= 1
                } else if rest.first == " " {
                    rest = rest.dropFirst()
                } else {
                    break
                }
                column += 1
                count += 1
            }
            return count
        }

        mutating func consumeQuoteMarker() -> Bool {
            var probe = self
            _ = probe.consumeSpaces(max: 3)
            guard probe.virtualSpaces == 0, probe.rest.first == ">" else { return false }
            probe.rest = probe.rest.dropFirst()
            probe.column += 1
            if probe.rest.first == " " {
                probe.rest = probe.rest.dropFirst()
                probe.column += 1
            } else if probe.rest.first == "\t" {
                let width = 4 - (probe.column % 4)
                probe.rest = probe.rest.dropFirst()
                probe.column += 1
                probe.virtualSpaces = width - 1
            }
            self = probe
            return true
        }

        mutating func consumeListIndent(_ indent: Int) -> Bool {
            var consumed = 0
            while consumed < indent {
                if virtualSpaces > 0 {
                    virtualSpaces -= 1
                    column += 1
                    consumed += 1
                } else if rest.first == " " {
                    rest = rest.dropFirst()
                    column += 1
                    consumed += 1
                } else if rest.first == "\t" {
                    let width = 4 - (column % 4)
                    rest = rest.dropFirst()
                    let needed = indent - consumed
                    if width > needed {
                        virtualSpaces = width - needed
                        column += needed
                        consumed = indent
                    } else {
                        column += width
                        consumed += width
                    }
                } else {
                    break
                }
            }
            return consumed >= indent
        }
    }

    static func fenceMarker(in line: Substring) -> OpeningFence? {
        var (cursor, containers) = stripContainerPrefixesWithContext(line)
        _ = cursor.consumeSpaces(max: 3)
        guard cursor.virtualSpaces == 0, let first = cursor.rest.first, first == "`" || first == "~" else { return nil }
        let count = cursor.rest.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        if first == "`", cursor.rest.dropFirst(count).contains("`") { return nil }
        return OpeningFence(char: first, count: count, containers: containers)
    }

    static func isClosingFence(_ line: Substring, matching opening: OpeningFence) -> Bool {
        guard var cursor = consumeContainers(opening.containers, from: line) else { return false }
        _ = cursor.consumeSpaces(max: 3)
        guard cursor.virtualSpaces == 0, cursor.rest.first == opening.char else { return false }
        let count = cursor.rest.prefix(while: { $0 == opening.char }).count
        return count >= opening.count && cursor.rest.dropFirst(count).allSatisfy { $0 == " " || $0 == "\t" }
    }

    static func continuesContainers(_ containers: [ContainerStep], on line: Substring) -> Bool {
        guard !containers.isEmpty else { return true }
        var cursor = LineCursor(rest: line)
        for step in containers {
            switch step {
            case .quote:
                guard cursor.consumeQuoteMarker() else { return false }
            case .list(let indent):
                if cursor.rest.allSatisfy({ $0 == " " || $0 == "\t" }) { continue }
                guard cursor.consumeListIndent(indent) else { return false }
            }
        }
        return true
    }

    static func stripContainerPrefixes(_ line: Substring) -> Substring {
        var (cursor, _) = stripContainerPrefixesWithContext(line)
        _ = cursor.consumeSpaces(max: 3)
        return cursor.rest
    }

    private static func stripContainerPrefixesWithContext(
        _ line: Substring
    ) -> (cursor: LineCursor, containers: [ContainerStep]) {
        var (cursor, containers) = (LineCursor(rest: line), [ContainerStep]())
        while true {
            if cursor.consumeQuoteMarker() {
                containers.append(.quote)
                continue
            }
            var probe = cursor
            let leading = probe.consumeSpaces(max: 3)
            if probe.virtualSpaces == 0, let afterList = stripListMarker(probe.rest) {
                let startColumn = probe.column
                for char in probe.rest[..<afterList.startIndex] {
                    probe.column += char == "\t" ? (4 - (probe.column % 4)) : 1
                }
                let width = probe.column - startColumn
                containers.append(.list(indent: leading + width))
                probe.rest = afterList
                cursor = probe
                continue
            }
            break
        }
        return (cursor, containers)
    }

    private static func consumeContainers(_ containers: [ContainerStep], from line: Substring) -> LineCursor? {
        var cursor = LineCursor(rest: line)
        for step in containers {
            switch step {
            case .quote: guard cursor.consumeQuoteMarker() else { return nil }
            case .list(let indent): guard cursor.consumeListIndent(indent) else { return nil }
            }
        }
        return cursor
    }

    private static func stripListMarker(_ slice: Substring) -> Substring? {
        if let first = slice.first, first == "-" || first == "*" || first == "+" {
            let after = slice.dropFirst()
            if after.first == " " || after.first == "\t" { return after.drop(while: { $0 == " " || $0 == "\t" }) }
        }
        let digits = slice.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count <= 9 {
            let afterDigits = slice.dropFirst(digits.count)
            if let punct = afterDigits.first, punct == "." || punct == ")" {
                let afterPunct = afterDigits.dropFirst()
                if afterPunct.first == " " || afterPunct.first == "\t" {
                    return afterPunct.drop(while: { $0 == " " || $0 == "\t" })
                }
            }
        }
        return nil
    }
}

enum ChatMarkdownIncrementalSplit {
    struct Plan: Equatable, Sendable {
        let frozenPrefixCount: Int
        let tailText: String
        let prefixLineOffset: Int
    }

    static func plan(
        previousText: String,
        previousElements: [ChatMarkdownElement],
        nextText: String
    ) -> Plan? {
        guard previousElements.count >= 2, nextText.utf8.starts(with: previousText.utf8) else { return nil }
        if nextText.contains("]:") { return nil }
        let prevLines = splitLines(previousText)
        let nextLines = splitLines(nextText)
        guard prevLines.count >= 3, nextLines.count >= prevLines.count else { return nil }

        guard let lastPrevStart = previousElements.last?.id.start?.line, lastPrevStart > 2 else { return nil }
        guard let prevBeforeLastStart = previousElements[previousElements.count - 2].id.start?.line,
            prevBeforeLastStart < lastPrevStart
        else { return nil }
        let splitLineIndex = lastPrevStart - 1
        guard splitLineIndex > 0, splitLineIndex < prevLines.count else { return nil }
        guard prevLines[splitLineIndex - 1].allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        let prefixLines = prevLines.prefix(splitLineIndex)
        guard !hasOpenFence(in: prefixLines), !ChatMarkdownDetailsParser.hasOpenDetails(in: prefixLines) else {
            return nil
        }

        let tailLines = Array(nextLines.dropFirst(splitLineIndex))
        guard let firstTailLine = tailLines.first, isSafeTailStart(firstTailLine) else { return nil }

        let tailText = tailLines.joined(separator: "\n")
        return Plan(
            frozenPrefixCount: previousElements.count - 1,
            tailText: tailText,
            prefixLineOffset: splitLineIndex
        )
    }

    private static func splitLines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
    }

    private static func hasOpenFence<S: Sequence>(in lines: S) -> Bool where S.Element == Substring {
        var openFence: ChatMarkdownFenceClassifier.OpeningFence?
        for line in lines {
            if let current = openFence {
                if ChatMarkdownFenceClassifier.isClosingFence(line, matching: current) { openFence = nil }
            } else if let opened = ChatMarkdownFenceClassifier.fenceMarker(in: line) {
                openFence = opened
            }
        }
        return openFence != nil
    }

    private static func isSafeTailStart(_ line: Substring) -> Bool {
        let trimmed = line.drop(while: { $0 == " " })
        guard !trimmed.isEmpty else { return false }
        if line.hasPrefix("    ") || line.hasPrefix("\t") { return false }
        let first = trimmed.first
        if first == ">" || first == "-" || first == "*" || first == "+" || first == "|" || first == "=" {
            return false
        }
        if first?.isNumber == true { return false }
        if ChatMarkdownDetailsParser.isDetailsBoundaryTailLine(trimmed) { return false }
        return true
    }
}
