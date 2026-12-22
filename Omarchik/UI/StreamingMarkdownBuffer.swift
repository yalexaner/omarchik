import Foundation

enum StreamingMarkdownBuffer {
    struct Output: Equatable, Sendable {
        let visibleText: String
        let hasWithheldTail: Bool
        let hasOpenToken: Bool

        init(visibleText: String, hasWithheldTail: Bool, hasOpenToken: Bool? = nil) {
            self.visibleText = visibleText
            self.hasWithheldTail = hasWithheldTail
            self.hasOpenToken = hasOpenToken ?? hasWithheldTail
        }
    }

    /// Holds back incomplete trailing inline Markdown spans (`**`, `*`, `~~`, `` ` ``, `[label](url`)
    /// during live streaming while exempting fenced code blocks, fence lines, list markers, and paired code spans.
    static func filter(_ text: String, isLive: Bool, forceFlush: Bool, minVisibleUTF8: Int = 0) -> Output {
        guard isLive, !forceFlush, !text.isEmpty else {
            return Output(visibleText: text, hasWithheldTail: false, hasOpenToken: false)
        }
        let lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        guard let paragraphLines = activeParagraphLines(in: lines), !paragraphLines.isEmpty else {
            return Output(visibleText: text, hasWithheldTail: false, hasOpenToken: false)
        }
        let joined = paragraphLines.map(String.init).joined(separator: "\n")
        let slice = joined[...]
        guard let cutIndex = earliestUnclosedInlineIndex(in: slice) else {
            return Output(visibleText: text, hasWithheldTail: false, hasOpenToken: false)
        }
        let cutOffset = slice.distance(from: slice.startIndex, to: cutIndex)
        guard let sourceCut = mapParagraphOffset(cutOffset, in: paragraphLines) else {
            return Output(visibleText: text, hasWithheldTail: false, hasOpenToken: false)
        }
        let candidate = String(text[..<sourceCut])
        if candidate.utf8.count < minVisibleUTF8 {
            return Output(visibleText: text, hasWithheldTail: false, hasOpenToken: true)
        }
        return Output(visibleText: candidate, hasWithheldTail: true, hasOpenToken: true)
    }

    private enum FenceLineAction {
        case insideOrFenceLine
        case outside(closedFence: Bool)
    }

    private static func activeParagraphLines(in lines: [Substring]) -> [Substring]? {
        var openFence: ChatMarkdownFenceClassifier.OpeningFence?
        var paragraph: [Substring] = []
        var activeQuoteDepth = 0
        var resetBeforeNext = false

        for (idx, line) in lines.enumerated() {
            let isLast = idx == lines.count - 1
            switch advanceFenceState(&openFence, on: line) {
            case .insideOrFenceLine:
                paragraph.removeAll()
                resetBeforeNext = false
                if isLast { return nil }
            case .outside(let closedFence):
                if closedFence || resetBeforeNext {
                    paragraph.removeAll()
                    resetBeforeNext = false
                }
                appendParagraphLine(
                    line, isLast: isLast, paragraph: &paragraph,
                    activeQuoteDepth: &activeQuoteDepth, resetBeforeNext: &resetBeforeNext
                )
            }
        }
        return openFence == nil ? paragraph : nil
    }

    private static func advanceFenceState(
        _ openFence: inout ChatMarkdownFenceClassifier.OpeningFence?, on line: Substring
    ) -> FenceLineAction {
        var exitedFence = false
        if let current = openFence {
            if !ChatMarkdownFenceClassifier.continuesContainers(current.containers, on: line) {
                openFence = nil
                exitedFence = true
            } else if ChatMarkdownFenceClassifier.isClosingFence(line, matching: current) {
                openFence = nil
                return .insideOrFenceLine
            } else {
                return .insideOrFenceLine
            }
        }
        if let opened = ChatMarkdownFenceClassifier.fenceMarker(in: line) {
            openFence = opened
            return .insideOrFenceLine
        }
        return .outside(closedFence: exitedFence)
    }

    private static func appendParagraphLine(
        _ line: Substring, isLast: Bool, paragraph: inout [Substring],
        activeQuoteDepth: inout Int, resetBeforeNext: inout Bool
    ) {
        let stripped = ChatMarkdownFenceClassifier.stripContainerPrefixes(line)
        if stripped.allSatisfy({ $0 == " " || $0 == "\t" }) {
            if !isLast { paragraph.removeAll() }
            return
        }
        if isThematicBreak(stripped) {
            paragraph.removeAll()
            return
        }
        let (quoteDepth, startsList) = containerBoundary(for: line)
        let isHeading = isATXHeading(stripped)
        if startsList || isHeading || (!paragraph.isEmpty && quoteDepth != activeQuoteDepth) {
            paragraph.removeAll()
        }
        activeQuoteDepth = quoteDepth
        paragraph.append(stripped)
        if isHeading { resetBeforeNext = true }
    }

    private static func mapParagraphOffset(_ offset: Int, in paragraphLines: [Substring]) -> Substring.Index? {
        var remaining = offset
        for slice in paragraphLines {
            let count = slice.count
            if remaining < count {
                return slice.index(slice.startIndex, offsetBy: remaining)
            }
            remaining -= count + 1
        }
        return nil
    }

    private static func containerBoundary(for line: Substring) -> (quoteDepth: Int, startsList: Bool) {
        var rest = line
        var quoteDepth = 0
        while true {
            let trimmed = dropUpToThreeSpaces(rest)
            guard trimmed.first == ">" else { break }
            quoteDepth += 1
            rest = trimmed.dropFirst()
            if rest.first == " " || rest.first == "\t" { rest = rest.dropFirst() }
        }
        let afterIndent = dropUpToThreeSpaces(rest)
        return (quoteDepth, startsWithListMarker(afterIndent))
    }

    private static func dropUpToThreeSpaces(_ slice: Substring) -> Substring {
        var rest = slice
        var count = 0
        while count < 3, rest.first == " " {
            rest = rest.dropFirst()
            count += 1
        }
        return rest
    }

    private static func startsWithListMarker(_ slice: Substring) -> Bool {
        if let first = slice.first, first == "-" || first == "*" || first == "+" {
            let after = slice.dropFirst()
            return after.first == " " || after.first == "\t"
        }
        let digits = slice.prefix(while: \.isNumber)
        guard !digits.isEmpty, digits.count <= 9 else { return false }
        let afterDigits = slice.dropFirst(digits.count)
        guard let punct = afterDigits.first, punct == "." || punct == ")" else { return false }
        let afterPunct = afterDigits.dropFirst()
        return afterPunct.first == " " || afterPunct.first == "\t"
    }

    private static func isATXHeading(_ slice: Substring) -> Bool {
        let hashes = slice.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return false }
        let after = slice.dropFirst(hashes)
        return after.isEmpty || after.first == " " || after.first == "\t"
    }

    private static func isThematicBreak(_ slice: Substring) -> Bool {
        let nonSpace = slice.filter { $0 != " " && $0 != "\t" }
        guard nonSpace.count >= 3, let first = nonSpace.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return nonSpace.allSatisfy { $0 == first }
    }

    private static func earliestUnclosedInlineIndex(in line: Substring) -> Substring.Index? {
        let (codeSpans, unclosedCodeStart) = scanBacktickSpans(in: line)
        var earliest = unclosedCodeStart
        let excluded = unclosedCodeStart.map { codeSpans + [$0..<line.endIndex] } ?? codeSpans
        if let linkStart = unclosedLinkIndex(in: line, excluding: excluded) {
            if earliest.map({ linkStart < $0 }) ?? true { earliest = linkStart }
        }
        for token in ["**", "~~", "*"] {
            if let tokenStart = unclosedDelimiterStart(token: token, in: line, excluding: excluded) {
                if earliest.map({ tokenStart < $0 }) ?? true { earliest = tokenStart }
            }
        }
        return earliest
    }

    private static func scanBacktickSpans(
        in line: Substring
    ) -> (spans: [Range<Substring.Index>], unclosedStart: Substring.Index?) {
        var spans: [Range<Substring.Index>] = []
        var idx = line.startIndex
        while idx < line.endIndex {
            if line[idx] == "\\" {
                idx = line.index(after: idx)
                if idx < line.endIndex { idx = line.index(after: idx) }
                continue
            }
            guard line[idx] == "`" else {
                idx = line.index(after: idx)
                continue
            }
            let openStart = idx
            let openEnd = line[idx...].firstIndex(where: { $0 != "`" }) ?? line.endIndex
            let openLen = line.distance(from: openStart, to: openEnd)
            var scan = openEnd
            var closeEnd: Substring.Index?
            while scan < line.endIndex {
                guard line[scan] == "`" else {
                    scan = line.index(after: scan)
                    continue
                }
                let runEnd = line[scan...].firstIndex(where: { $0 != "`" }) ?? line.endIndex
                if line.distance(from: scan, to: runEnd) == openLen {
                    closeEnd = runEnd
                    break
                }
                scan = runEnd
            }
            if let closeEnd {
                spans.append(openStart..<closeEnd)
                idx = closeEnd
            } else {
                return (spans, openStart)
            }
        }
        return (spans, nil)
    }

    private static func unclosedLinkIndex(
        in line: Substring, excluding excluded: [Range<Substring.Index>]
    ) -> Substring.Index? {
        var candidate: Substring.Index?
        var idx = line.startIndex
        var spanIdx = 0
        while idx < line.endIndex {
            while spanIdx < excluded.count, excluded[spanIdx].upperBound <= idx { spanIdx += 1 }
            if spanIdx < excluded.count, excluded[spanIdx].lowerBound <= idx {
                idx = excluded[spanIdx].upperBound
                spanIdx += 1
                continue
            }
            if line[idx] == "\\" {
                idx = line.index(after: idx)
                if idx < line.endIndex { idx = line.index(after: idx) }
                continue
            }
            if line[idx] == "[" { candidate = idx }
            idx = line.index(after: idx)
        }
        guard let openBracket = candidate else { return nil }
        guard let closeBracket = findClosingBracket(in: line, from: line.index(after: openBracket), excluding: excluded)
        else { return openBracket }
        let afterBracket = line.index(after: closeBracket)
        guard afterBracket < line.endIndex, line[afterBracket] == "(" else { return nil }
        let destStart = line.index(after: afterBracket)
        return hasCompleteLinkDestination(in: line, from: destStart) ? nil : openBracket
    }

    private static func findClosingBracket(
        in line: Substring, from start: Substring.Index, excluding excluded: [Range<Substring.Index>]
    ) -> Substring.Index? {
        var idx = start
        var spanIdx = 0
        while idx < line.endIndex {
            while spanIdx < excluded.count, excluded[spanIdx].upperBound <= idx { spanIdx += 1 }
            if spanIdx < excluded.count, excluded[spanIdx].lowerBound <= idx {
                idx = excluded[spanIdx].upperBound
                spanIdx += 1
                continue
            }
            if line[idx] == "\\" {
                idx = line.index(after: idx)
                if idx < line.endIndex { idx = line.index(after: idx) }
                continue
            }
            if line[idx] == "]" { return idx }
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func hasCompleteLinkDestination(in line: Substring, from start: Substring.Index) -> Bool {
        var depth = 1
        var idx = start
        while idx < line.endIndex {
            let char = line[idx]
            if char == "\\" {
                idx = line.index(after: idx)
                if idx < line.endIndex { idx = line.index(after: idx) }
                continue
            }
            if char == "(" {
                depth += 1
            } else if char == ")" {
                depth -= 1
                if depth == 0 { return true }
            }
            idx = line.index(after: idx)
        }
        return false
    }

    private static func unclosedDelimiterStart(
        token: String, in line: Substring, excluding excluded: [Range<Substring.Index>]
    ) -> Substring.Index? {
        var lastUnpaired: Substring.Index?
        var idx = line.startIndex
        var spanIdx = 0
        while idx < line.endIndex {
            while spanIdx < excluded.count, excluded[spanIdx].upperBound <= idx { spanIdx += 1 }
            if spanIdx < excluded.count, excluded[spanIdx].lowerBound <= idx {
                idx = excluded[spanIdx].upperBound
                spanIdx += 1
                continue
            }
            if line[idx] == "\\" {
                idx = line.index(after: idx)
                if idx < line.endIndex { idx = line.index(after: idx) }
                continue
            }
            if line[idx...].hasPrefix(token) {
                if token == "*", line[idx...].hasPrefix("**") {
                    idx = line.index(idx, offsetBy: 2)
                    continue
                }
                lastUnpaired = lastUnpaired == nil ? idx : nil
                idx = line.index(idx, offsetBy: token.count)
                continue
            }
            idx = line.index(after: idx)
        }
        return lastUnpaired
    }
}
