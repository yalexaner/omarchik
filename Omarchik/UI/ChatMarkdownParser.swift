import Foundation
import Markdown

struct ChatMarkdownSource: Hashable, Equatable, Sendable {
    let text: String

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text.utf8.elementsEqual(rhs.text.utf8) }
    func hash(into hasher: inout Hasher) {
        hasher.combine(text.utf8.count)
        for byte in text.utf8 { hasher.combine(byte) }
    }

    func extends(_ source: Self) -> Bool { text.utf8.starts(with: source.text.utf8) }

}

struct ChatMarkdownElement: Equatable, Identifiable, Sendable {
    struct ElementID: Hashable, Sendable {
        let start: SourceLocation?
        let fallback: Int?

        init(start: SourceLocation?, fallback: Int?) {
            self.start = start
            self.fallback = fallback
        }

        init(_ markup: any Markup) {
            start = markup.range?.lowerBound
            fallback = start == nil ? markup.indexInParent : nil
        }
    }

    struct Item: Equatable, Identifiable, Sendable {
        let id: ElementID
        let ordinal: String?
        let checked: Bool?
        let blocks: [ChatMarkdownElement]

        var marker: String { ordinal ?? "•" }
        var visibleMarker: String? { checked == nil ? marker : ordinal }
    }

    enum Kind: Equatable, Sendable {
        case paragraph(AttributedString)
        case heading(level: Int, text: AttributedString)
        case list([Item])
        case quote([ChatMarkdownElement])
        case rule
        case code(String, language: String)
        case table(ChatMarkdownTable)
        case details(summary: AttributedString, defaultOpen: Bool, isClosed: Bool, blocks: [ChatMarkdownElement])
    }

    let id: ElementID
    let kind: Kind
    let isClosedFence: Bool

    init(id: ElementID, kind: Kind, isClosedFence: Bool = true) {
        self.id = id
        self.kind = kind
        self.isClosedFence = isClosedFence
    }
}

struct ChatMarkdownTable: Equatable, Sendable {
    enum Alignment: Equatable, Sendable { case left, center, right }

    struct Cell: Equatable, Identifiable, Sendable {
        let id: ChatMarkdownElement.ElementID
        let alignment: Alignment
        let text: AttributedString
    }

    struct Row: Equatable, Identifiable, Sendable {
        let id: ChatMarkdownElement.ElementID
        let cells: [Cell]
    }

    let header: Row
    let rows: [Row]
}

actor ChatMarkdownParser {
    static let shared = ChatMarkdownParser()

    private final class Entry {
        let elements: [ChatMarkdownElement]

        init(_ elements: [ChatMarkdownElement]) { self.elements = elements }
    }

    private let cache = NSCache<NSData, Entry>()

    init() {
        cache.totalCostLimit = 4 * 1_024 * 1_024
        cache.countLimit = 64
    }

    func parse(
        _ source: ChatMarkdownSource,
        authoritative: Bool = true,
        previous: (source: ChatMarkdownSource, elements: [ChatMarkdownElement])? = nil
    ) async -> [ChatMarkdownElement] {
        guard !Task.isCancelled else { return [] }
        let bytes = Data(source.text.utf8)
        let key = bytes as NSData
        if let entry = cache.object(forKey: key) { return entry.elements }
        if !authoritative, let previous, let plan = incrementalPlan(for: source, previous: previous) {
            let tailDoc = Document(parsing: plan.tailText, options: [.disableSmartOpts])
            let tailLines = plan.tailText.split(omittingEmptySubsequences: false) {
                $0 == "\n" || $0 == "\r" || $0 == "\r\n"
            }
            let tailElements = Self.blocks(in: tailDoc, lines: tailLines).map {
                $0.rebased(byLineOffset: plan.prefixLineOffset)
            }
            return Array(previous.elements.prefix(plan.frozenPrefixCount)) + tailElements
        }
        let document = Document(parsing: source.text, options: [.disableSmartOpts])
        let lines = source.text.split(omittingEmptySubsequences: false) {
            $0 == "\n" || $0 == "\r" || $0 == "\r\n"
        }
        let elements = Self.blocks(in: document, lines: lines)
        if !Task.isCancelled { cache.setObject(Entry(elements), forKey: key, cost: bytes.count * 3) }
        return elements
    }

    private func incrementalPlan(
        for source: ChatMarkdownSource,
        previous: (source: ChatMarkdownSource, elements: [ChatMarkdownElement])
    ) -> ChatMarkdownIncrementalSplit.Plan? {
        ChatMarkdownIncrementalSplit.plan(
            previousText: previous.source.text,
            previousElements: previous.elements,
            nextText: source.text
        )
    }

    static func standardBlock(for child: any Markup, lines: [Substring]) -> ChatMarkdownElement? {
        guard let kind = kind(of: child, lines: lines) else { return nil }
        let closed: Bool =
            if let code = child as? CodeBlock {
                ChatMarkdownFenceClassifier.isClosedFence(codeBlock: code, lines: lines)
            } else {
                true
            }
        return ChatMarkdownElement(id: .init(child), kind: kind, isClosedFence: closed)
    }

    private static func blocks(in markup: any Markup, lines: [Substring]) -> [ChatMarkdownElement] {
        ChatMarkdownDetailsParser.parseBlocks(in: markup, lines: lines)
    }

    private static func kind(of markup: any Markup, lines: [Substring]) -> ChatMarkdownElement.Kind? {
        switch markup {
        case let heading as Heading: .heading(level: heading.level, text: inline(heading))
        case let paragraph as Paragraph: .paragraph(inline(paragraph))
        case let list as OrderedList: .list(items(list, start: list.startIndex, lines: lines))
        case let list as UnorderedList: .list(items(list, start: nil, lines: lines))
        case let quote as BlockQuote: .quote(blocks(in: quote, lines: lines))
        case is ThematicBreak: .rule
        case let code as CodeBlock: .code(codeText(code.code), language: codeLanguage(code.language))
        case let table as Table: .table(tableContent(table))
        case let html as HTMLBlock: .paragraph(AttributedString(html.rawHTML))
        default: nil
        }
    }

    private static func codeText(_ code: String) -> String {
        code.hasSuffix("\n") ? String(code.dropLast()) : code
    }

    private static func codeLanguage(_ language: String?) -> String {
        language?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    }

    private static func items(_ list: any Markup, start: UInt?, lines: [Substring]) -> [ChatMarkdownElement.Item] {
        list.children.compactMap { child in
            guard let item = child as? ListItem else { return nil }
            let ordinal = start.map { "\($0 + UInt(item.indexInParent))." }
            var content = blocks(in: item, lines: lines)
            let checked =
                item.checkbox.map { $0 == .checked } ?? nestedTaskCheckbox(item, lines: lines, content: &content)
            return .init(id: .init(item), ordinal: ordinal, checked: checked, blocks: content)
        }
    }

    private static func nestedTaskCheckbox(
        _ item: ListItem, lines: [Substring], content: inout [ChatMarkdownElement]
    ) -> Bool? {
        // cmark-gfm can leave a nested task marker as paragraph text. Check the original bytes
        // before stripping it so escaped markers and styled text retain their literal rendering.
        guard let block = content.first, case .paragraph(let text) = block.kind,
            let start = item.child(at: 0)?.range?.lowerBound, lines.indices.contains(start.line - 1), start.column > 0
        else { return nil }
        let source = lines[start.line - 1].utf8.dropFirst(start.column - 1)
        guard let marker = String(bytes: source.prefix(4), encoding: .utf8), text.characters.starts(with: marker)
        else { return nil }
        let normalized = marker.lowercased().replacingOccurrences(of: "\t", with: " ")
        guard normalized == "[x] " || normalized == "[ ] " else { return nil }
        let body = text.characters.index(text.startIndex, offsetBy: 4)
        content[0] = ChatMarkdownElement(id: block.id, kind: .paragraph(AttributedString(text[body...])))
        return normalized == "[x] "
    }

    private static func tableContent(_ table: Table) -> ChatMarkdownTable {
        let alignments: [ChatMarkdownTable.Alignment] = table.columnAlignments.map {
            switch $0 {
            case .center: .center
            case .right: .right
            default: .left
            }
        }
        func row(_ markup: any Markup) -> ChatMarkdownTable.Row {
            let cells = markup.children.map { cell in
                let index = cell.indexInParent
                return ChatMarkdownTable.Cell(
                    id: .init(cell), alignment: alignments.indices.contains(index) ? alignments[index] : .left,
                    text: inline(cell)
                )
            }
            return ChatMarkdownTable.Row(id: .init(markup), cells: cells)
        }
        return ChatMarkdownTable(header: row(table.head), rows: table.body.children.map(row))
    }

    private struct InlineAccumulator {
        var output = AttributedString()
        var inSummary = false
        var needsSpaceAfterSummary = false

        mutating func append(_ text: String, styles: InlinePresentationIntent, link: URL?) {
            if needsSpaceAfterSummary {
                needsSpaceAfterSummary = false
                if shouldInsertSummarySpace(before: text) {
                    output.append(AttributedString(" "))
                }
            }
            var effectiveStyles = styles
            if inSummary { effectiveStyles.insert(.stronglyEmphasized) }
            var attributes = AttributeContainer()
            if !effectiveStyles.isEmpty { attributes.inlinePresentationIntent = effectiveStyles }
            attributes.link = link
            output.append(AttributedString(text, attributes: attributes))
        }

        private func shouldInsertSummarySpace(before text: String) -> Bool {
            guard let last = output.characters.last, let first = text.first else { return false }
            return !last.isWhitespace && !last.isNewline && !first.isWhitespace && !first.isNewline
        }
    }

    static func inlineAttributedString(from markup: any Markup) -> AttributedString {
        inline(markup.children)
    }

    static func inlineAttributedString(from children: [any Markup]) -> AttributedString {
        inline(children)
    }

    static func splitParagraphOnCloseDetails(_ paragraph: Paragraph, maxCloses: Int) -> [ChatMarkdownElement?]? {
        guard maxCloses > 0 else { return nil }
        var segments: [[any Markup]] = []
        var current: [any Markup] = []
        var closes = 0
        for child in paragraph.children {
            let isCloseDetails =
                (child as? InlineHTML).map {
                    ChatMarkdownDetailsParser.classifyInlineHTML($0.rawHTML) == .closeDetails
                } == true
            if closes < maxCloses, isCloseDetails {
                segments.append(current)
                current = []
                closes += 1
            } else {
                current.append(child)
            }
        }
        guard closes > 0 else { return nil }
        segments.append(current)
        return segments.enumerated().map { index, children in
            inlineParagraphElement(
                from: children,
                leadingIn: index == 0 ? paragraph : nil,
                fallbackIndex: paragraph.indexInParent
            )
        }
    }

    private static func inlineParagraphElement(
        from children: [any Markup],
        leadingIn paragraph: Paragraph?,
        fallbackIndex: Int
    ) -> ChatMarkdownElement? {
        let trimmed = trimWhitespace(inlineAttributedString(from: children))
        guard !trimmed.characters.isEmpty else { return nil }
        let elementID: ChatMarkdownElement.ElementID
        if let paragraph {
            elementID = .init(paragraph)
        } else {
            let anchor = children.first { !($0 is SoftBreak || $0 is LineBreak) } ?? children.first
            elementID = ChatMarkdownElement.ElementID(
                start: anchor?.range?.lowerBound,
                fallback: anchor?.range?.lowerBound == nil ? fallbackIndex : nil
            )
        }
        return ChatMarkdownElement(id: elementID, kind: .paragraph(trimmed))
    }

    private static func trimWhitespace(_ attributed: AttributedString) -> AttributedString {
        let chars = attributed.characters
        guard let first = chars.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }),
            let last = chars.lastIndex(where: { !$0.isWhitespace && !$0.isNewline })
        else { return AttributedString() }
        return AttributedString(attributed[first...last])
    }

    private static func inline(_ markup: any Markup) -> AttributedString {
        inline(markup.children)
    }

    private static func inline<S: Sequence>(_ children: S) -> AttributedString where S.Element == any Markup {
        var accumulator = InlineAccumulator()
        for child in children {
            appendInline(child, styles: [], link: nil, into: &accumulator)
        }
        return accumulator.output
    }

    private static func appendInline(
        _ markup: any Markup, styles: InlinePresentationIntent, link: URL?, into accumulator: inout InlineAccumulator
    ) {
        if let html = markup as? InlineHTML {
            applyInlineHTML(html.rawHTML, styles: styles, link: link, into: &accumulator)
            return
        }
        var styles = styles
        var link = link
        switch markup {
        case is Strong: styles.insert(.stronglyEmphasized)
        case is Emphasis: styles.insert(.emphasized)
        case is Strikethrough: styles.insert(.strikethrough)
        case is InlineCode: styles.insert(.code)
        case let destination as Markdown.Link: link = linkURL(destination.destination)
        default: break
        }
        if let text = inlineText(markup) {
            if markup is LineBreak || markup is SoftBreak { accumulator.needsSpaceAfterSummary = false }
            accumulator.append(text, styles: styles, link: link)
        } else {
            for child in markup.children { appendInline(child, styles: styles, link: link, into: &accumulator) }
        }
    }

    private static func applyInlineHTML(
        _ rawHTML: String, styles: InlinePresentationIntent, link: URL?, into accumulator: inout InlineAccumulator
    ) {
        switch ChatMarkdownDetailsParser.classifyInlineHTML(rawHTML) {
        case .lineBreak:
            accumulator.needsSpaceAfterSummary = false
            accumulator.append("\n", styles: styles, link: link)
        case .openDetails, .closeDetails:
            break
        case .openSummary:
            accumulator.inSummary = true
            accumulator.needsSpaceAfterSummary = false
        case .closeSummary:
            accumulator.inSummary = false
            accumulator.needsSpaceAfterSummary = true
        case .passthrough:
            accumulator.append(rawHTML, styles: styles, link: link)
        }
    }

    private static func inlineText(_ markup: any Markup) -> String? {
        switch markup {
        case let literal as Markdown.Text: literal.string
        case let code as InlineCode: code.code
        case is LineBreak, is SoftBreak: "\n"
        default: nil
        }
    }

    private static func linkURL(_ destination: String?) -> URL? {
        guard let destination, let url = URL(string: destination),
            let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme)
        else { return nil }
        return url
    }
}
