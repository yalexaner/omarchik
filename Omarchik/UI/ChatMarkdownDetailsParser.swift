import Foundation
import Markdown

enum ChatMarkdownInlineHTMLAction: Equatable, Sendable {
    case lineBreak, openDetails, closeDetails, openSummary, closeSummary, passthrough
}

enum ChatMarkdownDetailsParser {
    private enum TagKind {
        case openDetails(defaultOpen: Bool)
        case closeDetails
        case openSummary
        case closeSummary
    }

    private struct HTMLTagToken {
        let kind: TagKind
        let range: Range<String.Index>
    }

    private struct FragmentOffset {
        let lineOffset: Int
        let firstLineColumnOffset: Int
    }

    private struct HTMLBlockContext {
        let raw: String
        let htmlStart: SourceLocation?
        let fallbackIndex: Int
    }

    private struct OpenDetailsFrame {
        let id: ChatMarkdownElement.ElementID
        var summary: AttributedString?
        let defaultOpen: Bool
        var blocks: [ChatMarkdownElement]
    }

    private struct ParseAccumulator {
        var openFrames: [OpenDetailsFrame] = []
        var output: [ChatMarkdownElement] = []

        mutating func append(_ element: ChatMarkdownElement) {
            if !openFrames.isEmpty {
                openFrames[openFrames.count - 1].blocks.append(element)
            } else {
                output.append(element)
            }
        }

        mutating func closeTopFrame(isClosed: Bool = true) {
            guard let frame = openFrames.popLast() else { return }
            let kind = ChatMarkdownElement.Kind.details(
                summary: frame.summary ?? AttributedString("Details"),
                defaultOpen: frame.defaultOpen, isClosed: isClosed, blocks: frame.blocks
            )
            append(ChatMarkdownElement(id: frame.id, kind: kind))
        }

        mutating func flushUnclosedFrames() {
            while !openFrames.isEmpty { closeTopFrame(isClosed: false) }
        }
    }

    static func parseBlocks(in markup: any Markup, lines: [Substring]) -> [ChatMarkdownElement] {
        var state = ParseAccumulator()
        for child in markup.children {
            if let html = child as? HTMLBlock {
                processHTMLBlock(html, into: &state)
                continue
            }
            let closingSegments = (child as? Paragraph).flatMap {
                ChatMarkdownParser.splitParagraphOnCloseDetails($0, maxCloses: state.openFrames.count)
            }
            if let closingSegments {
                for (index, element) in closingSegments.enumerated() {
                    if let element { state.append(element) }
                    if index < closingSegments.count - 1 { state.closeTopFrame() }
                }
                continue
            }
            if let element = ChatMarkdownParser.standardBlock(for: child, lines: lines) {
                state.append(element)
            }
        }
        state.flushUnclosedFrames()
        return state.output
    }

    static func classifyInlineHTML(_ rawHTML: String) -> ChatMarkdownInlineHTMLAction {
        let trimmed = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "<", trimmed.last == ">" else { return .passthrough }
        let inner = trimmed.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty else { return .passthrough }
        if inner.first == "/" {
            let name = inner.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return name == "details" ? .closeDetails : (name == "summary" ? .closeSummary : .passthrough)
        }
        let body = inner.hasSuffix("/") ? inner.dropLast().trimmingCharacters(in: .whitespacesAndNewlines) : inner
        switch body.prefix(while: { !$0.isWhitespace }).lowercased() {
        case "br": return .lineBreak
        case "details": return inner.hasSuffix("/") ? .passthrough : .openDetails
        case "summary": return inner.hasSuffix("/") ? .passthrough : .openSummary
        default: return .passthrough
        }
    }

    static func hasOpenDetails<S: Sequence>(in lines: S) -> Bool where S.Element == Substring {
        var openFence: ChatMarkdownFenceClassifier.OpeningFence?
        var detailsDepth = 0
        for line in lines {
            if let current = openFence {
                if ChatMarkdownFenceClassifier.isClosingFence(line, matching: current) { openFence = nil }
                continue
            }
            if let opened = ChatMarkdownFenceClassifier.fenceMarker(in: line) {
                openFence = opened
                continue
            }
            for token in scanLineTags(in: line) {
                if case .openDetails = token.kind { detailsDepth += 1 }
                if case .closeDetails = token.kind { detailsDepth = max(0, detailsDepth - 1) }
            }
        }
        return detailsDepth > 0
    }

    static func isDetailsBoundaryTailLine(_ trimmedLine: Substring) -> Bool {
        let lowered = trimmedLine.prefix(12).lowercased()
        return lowered.hasPrefix("</details") || lowered.hasPrefix("</summary")
            || lowered == "<summary" || lowered.hasPrefix("<summary>")
            || lowered.hasPrefix("<summary ") || lowered.hasPrefix("<summary\t")
    }

    private static func processHTMLBlock(_ html: HTMLBlock, into state: inout ParseAccumulator) {
        let raw = html.rawHTML
        let tokens = scanBlockTags(in: raw)
        guard !tokens.isEmpty else {
            state.append(ChatMarkdownElement(id: .init(html), kind: .paragraph(AttributedString(raw))))
            return
        }
        let context = HTMLBlockContext(raw: raw, htmlStart: html.range?.lowerBound, fallbackIndex: html.indexInParent)
        var cursor = raw.startIndex
        var collectingSummaryStart: String.Index?

        for token in tokens {
            if collectingSummaryStart == nil, cursor < token.range.lowerBound {
                appendFragment(cursor..<token.range.lowerBound, context: context, into: &state)
            }
            applyTagToken(token, context: context, collectingSummaryStart: &collectingSummaryStart, into: &state)
            cursor = token.range.upperBound
        }

        if let summaryStart = collectingSummaryStart, !state.openFrames.isEmpty {
            state.openFrames[state.openFrames.count - 1].summary = parseSummaryInline(raw[summaryStart..<raw.endIndex])
        } else if cursor < raw.endIndex {
            appendFragment(cursor..<raw.endIndex, context: context, into: &state)
        }
    }

    private static func applyTagToken(
        _ token: HTMLTagToken, context: HTMLBlockContext,
        collectingSummaryStart: inout String.Index?, into state: inout ParseAccumulator
    ) {
        let raw = context.raw
        switch token.kind {
        case .openDetails(let defaultOpen):
            finishPendingSummary(before: token.range.lowerBound, in: raw, start: &collectingSummaryStart, into: &state)
            let location = sourceLocation(of: token.range.lowerBound, in: raw, htmlStart: context.htmlStart)
            let elementID = ChatMarkdownElement.ElementID(
                start: location, fallback: location == nil ? context.fallbackIndex : nil
            )
            state.openFrames.append(OpenDetailsFrame(id: elementID, summary: nil, defaultOpen: defaultOpen, blocks: []))
        case .openSummary:
            if !state.openFrames.isEmpty, state.openFrames[state.openFrames.count - 1].summary == nil {
                collectingSummaryStart = token.range.upperBound
            }
        case .closeSummary:
            finishPendingSummary(before: token.range.lowerBound, in: raw, start: &collectingSummaryStart, into: &state)
        case .closeDetails:
            finishPendingSummary(before: token.range.lowerBound, in: raw, start: &collectingSummaryStart, into: &state)
            state.closeTopFrame()
        }
    }

    private static func finishPendingSummary(
        before end: String.Index, in raw: String, start: inout String.Index?, into state: inout ParseAccumulator
    ) {
        guard let summaryStart = start else { return }
        if !state.openFrames.isEmpty {
            state.openFrames[state.openFrames.count - 1].summary = parseSummaryInline(raw[summaryStart..<end])
        }
        start = nil
    }

    private static func appendFragment(
        _ range: Range<String.Index>, context: HTMLBlockContext, into state: inout ParseAccumulator
    ) {
        let raw = context.raw
        var effectiveStart = range.lowerBound
        if isMidLine(effectiveStart, in: raw) {
            while effectiveStart < range.upperBound, raw[effectiveStart] == " " || raw[effectiveStart] == "\t" {
                effectiveStart = raw.index(after: effectiveStart)
            }
        }
        let slice = raw[effectiveStart..<range.upperBound]
        guard !slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let fragmentText = String(slice)
        let fragmentDoc = Document(parsing: fragmentText, options: [.disableSmartOpts])
        let fragmentLines = fragmentText.split(omittingEmptySubsequences: false) {
            $0 == "\n" || $0 == "\r" || $0 == "\r\n"
        }
        let offset = fragmentOffset(of: effectiveStart, in: raw, htmlStart: context.htmlStart)
        for element in parseBlocks(in: fragmentDoc, lines: fragmentLines) {
            state.append(
                element.rebased(byLineOffset: offset.lineOffset, firstLineColumnOffset: offset.firstLineColumnOffset)
            )
        }
    }

    private static func parseSummaryInline(_ rawSummary: Substring) -> AttributedString {
        let trimmed = rawSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return AttributedString("Details") }
        let document = Document(parsing: trimmed, options: [.disableSmartOpts])
        var result = AttributedString()
        for child in document.children {
            let inline = ChatMarkdownParser.inlineAttributedString(from: child)
            guard !inline.characters.isEmpty else { continue }
            if !result.characters.isEmpty { result.append(AttributedString(" ")) }
            result.append(inline)
        }
        let plain = String(result.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? AttributedString("Details") : result
    }

    private static func scanBlockTags(in raw: String) -> [HTMLTagToken] {
        var tokens: [HTMLTagToken] = []
        var openFence: ChatMarkdownFenceClassifier.OpeningFence?
        var lineStart = raw.startIndex
        while lineStart < raw.endIndex {
            let (lineEnd, nextLineStart) = lineBounds(in: raw, from: lineStart)
            let lineSlice = raw[lineStart..<lineEnd]
            if let current = openFence {
                if ChatMarkdownFenceClassifier.isClosingFence(lineSlice, matching: current) { openFence = nil }
            } else if let opened = ChatMarkdownFenceClassifier.fenceMarker(in: lineSlice) {
                openFence = opened
            } else {
                tokens.append(contentsOf: scanLineTags(in: lineSlice))
            }
            lineStart = nextLineStart
        }
        return tokens
    }

    private static func lineBounds(in text: String, from start: String.Index) -> (String.Index, String.Index) {
        var cursor = start
        while cursor < text.endIndex {
            let char = text[cursor]
            if char == "\n" || char == "\r" || char == "\r\n" { return (cursor, text.index(after: cursor)) }
            cursor = text.index(after: cursor)
        }
        return (text.endIndex, text.endIndex)
    }

    private static func scanLineTags(in line: Substring) -> [HTMLTagToken] {
        var tokens: [HTMLTagToken] = []
        var cursor = line.startIndex
        while cursor < line.endIndex {
            if line[cursor] == "`" {
                cursor = skipInlineBacktickSpan(in: line, from: cursor)
                continue
            }
            if line[cursor] == "<", let token = matchTag(in: line, at: cursor) {
                tokens.append(token)
                cursor = token.range.upperBound
                continue
            }
            cursor = line.index(after: cursor)
        }
        return tokens
    }

    private static func skipInlineBacktickSpan(in line: Substring, from start: String.Index) -> String.Index {
        let openEnd = line[start...].firstIndex(where: { $0 != "`" }) ?? line.endIndex
        let openLength = line.distance(from: start, to: openEnd)
        var scan = openEnd
        while scan < line.endIndex {
            guard line[scan] == "`" else {
                scan = line.index(after: scan)
                continue
            }
            let closeEnd = line[scan...].firstIndex(where: { $0 != "`" }) ?? line.endIndex
            if line.distance(from: scan, to: closeEnd) == openLength { return closeEnd }
            scan = closeEnd
        }
        return openEnd
    }

    private static func matchTag(in slice: Substring, at start: String.Index) -> HTMLTagToken? {
        guard let closeAngle = slice[start...].firstIndex(of: ">") else { return nil }
        let afterClose = slice.index(after: closeAngle)
        let inner = slice[slice.index(after: start)..<closeAngle].trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else { return nil }
        if inner.first == "/" {
            let name = inner.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
            if name == "details" { return HTMLTagToken(kind: .closeDetails, range: start..<afterClose) }
            if name == "summary" { return HTMLTagToken(kind: .closeSummary, range: start..<afterClose) }
            return nil
        }
        if inner.hasSuffix("/") { return nil }
        let tagName = inner.prefix(while: { !$0.isWhitespace }).lowercased()
        let attrSlice = inner.dropFirst(tagName.count)
        switch tagName {
        case "details":
            return HTMLTagToken(
                kind: .openDetails(defaultOpen: hasOpenAttribute(in: attrSlice)), range: start..<afterClose
            )
        case "summary":
            return HTMLTagToken(kind: .openSummary, range: start..<afterClose)
        default:
            return nil
        }
    }

    private static func hasOpenAttribute(in attributes: Substring) -> Bool {
        var cursor = attributes.startIndex
        while cursor < attributes.endIndex {
            while cursor < attributes.endIndex, attributes[cursor].isWhitespace {
                cursor = attributes.index(after: cursor)
            }
            guard cursor < attributes.endIndex else { break }
            let nameStart = cursor
            while cursor < attributes.endIndex, !attributes[cursor].isWhitespace, attributes[cursor] != "=" {
                cursor = attributes.index(after: cursor)
            }
            let name = attributes[nameStart..<cursor].lowercased()
            while cursor < attributes.endIndex, attributes[cursor].isWhitespace {
                cursor = attributes.index(after: cursor)
            }
            if cursor < attributes.endIndex, attributes[cursor] == "=" {
                cursor = skipAttributeValue(in: attributes, afterEquals: attributes.index(after: cursor))
            }
            if name == "open" { return true }
        }
        return false
    }

    private static func skipAttributeValue(in slice: Substring, afterEquals start: String.Index) -> String.Index {
        var cursor = start
        while cursor < slice.endIndex, slice[cursor].isWhitespace { cursor = slice.index(after: cursor) }
        guard cursor < slice.endIndex else { return cursor }
        let first = slice[cursor]
        if first == "\"" || first == "'" {
            cursor = slice.index(after: cursor)
            while cursor < slice.endIndex, slice[cursor] != first { cursor = slice.index(after: cursor) }
            return cursor < slice.endIndex ? slice.index(after: cursor) : cursor
        }
        while cursor < slice.endIndex, !slice[cursor].isWhitespace { cursor = slice.index(after: cursor) }
        return cursor
    }

    private static func isMidLine(_ index: String.Index, in raw: String) -> Bool {
        guard index > raw.startIndex else { return false }
        let prev = raw[raw.index(before: index)]
        return prev != "\n" && prev != "\r" && prev != "\r\n"
    }

    private static func fragmentOffset(
        of index: String.Index, in raw: String, htmlStart: SourceLocation?
    ) -> FragmentOffset {
        guard let htmlStart else { return FragmentOffset(lineOffset: 0, firstLineColumnOffset: 0) }
        var newlineCount = 0
        var lastLineStart = raw.startIndex
        var cursor = raw.startIndex
        while cursor < index {
            let char = raw[cursor]
            cursor = raw.index(after: cursor)
            if char == "\n" || char == "\r" || char == "\r\n" {
                newlineCount += 1
                lastLineStart = cursor
            }
        }
        let columnInLine = raw[lastLineStart..<index].utf8.count
        let baseColumn = newlineCount == 0 ? max(0, htmlStart.column - 1) : 0
        return FragmentOffset(
            lineOffset: max(0, htmlStart.line - 1) + newlineCount,
            firstLineColumnOffset: baseColumn + columnInLine
        )
    }

    private static func sourceLocation(
        of index: String.Index, in raw: String, htmlStart: SourceLocation?
    ) -> SourceLocation? {
        guard let htmlStart else { return nil }
        let offset = fragmentOffset(of: index, in: raw, htmlStart: htmlStart)
        return SourceLocation(
            line: offset.lineOffset + 1, column: offset.firstLineColumnOffset + 1, source: htmlStart.source
        )
    }
}
