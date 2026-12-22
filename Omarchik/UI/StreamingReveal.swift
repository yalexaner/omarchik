import Foundation
import SwiftUI

struct StreamingRevealClock: Equatable, Sendable {
    struct Span: Equatable, Sendable {
        let range: Range<Int>
        let startTime: TimeInterval
    }

    private static let epsilon: TimeInterval = 1e-9
    static let maxAnimatedClusters = 16

    let fadeDuration: TimeInterval
    let wordStagger: TimeInterval
    let maxBacklog: TimeInterval
    private(set) var renderedText = ""
    private(set) var spans: [Span] = []

    init(
        fadeDuration: TimeInterval = 0.14,
        wordStagger: TimeInterval = 0.028,
        maxBacklog: TimeInterval = 0.50
    ) {
        self.fadeDuration = max(0.01, fadeDuration)
        self.wordStagger = max(0, wordStagger)
        self.maxBacklog = max(0.01, maxBacklog)
    }

    var revealedCount: Int { renderedText.count }

    mutating func update(renderedText nextText: String, at now: TimeInterval) {
        pruneCompleted(at: now)
        if nextText == renderedText { return }
        let commonPrefix = Self.commonCharacterPrefixCount(renderedText, nextText)
        let nextCount = nextText.count

        spans = spans.compactMap { span in
            guard span.range.lowerBound < commonPrefix else { return nil }
            let upper = min(span.range.upperBound, commonPrefix)
            return upper > span.range.lowerBound
                ? Span(range: span.range.lowerBound..<upper, startTime: span.startTime)
                : nil
        }

        if nextCount > commonPrefix {
            let clusters = Self.boundedWordClusters(in: nextText, from: commonPrefix, limit: Self.maxAnimatedClusters)
            let lastStart = spans.map(\.startTime).max()
            let baseStart = lastStart.map { max(now, $0 + wordStagger) } ?? now
            let availableBacklog = max(0, (now + maxBacklog) - baseStart)
            let step: TimeInterval =
                if clusters.count > 1 {
                    min(wordStagger, availableBacklog / Double(clusters.count - 1))
                } else {
                    0
                }
            for (index, range) in clusters.enumerated() {
                let start = min(now + maxBacklog, baseStart + Double(index) * step)
                spans.append(Span(range: range, startTime: start))
            }
            compactExcessSpans(limit: Self.maxAnimatedClusters)
        }
        renderedText = nextText
    }

    mutating func settleAll(renderedText nextText: String) {
        renderedText = nextText
        spans.removeAll()
    }

    mutating func reset() {
        renderedText = ""
        spans.removeAll()
    }

    func isFading(at now: TimeInterval) -> Bool {
        spans.contains { now - $0.startTime + Self.epsilon < fadeDuration }
    }

    func latestFinishTime(at now: TimeInterval) -> TimeInterval? {
        activeSpans(at: now).map { $0.startTime + fadeDuration }.max()
    }

    func opacity(forCharacterIndex index: Int, at now: TimeInterval) -> Double {
        guard index >= 0, index < revealedCount else { return 0 }
        for span in spans where span.range.contains(index) {
            let elapsed = now - span.startTime
            if elapsed + Self.epsilon >= fadeDuration { return 1 }
            return min(1, max(0, elapsed / fadeDuration))
        }
        return 1
    }

    func activeSpans(at now: TimeInterval) -> [Span] {
        spans.filter { now - $0.startTime + Self.epsilon < fadeDuration }
    }

    private mutating func pruneCompleted(at now: TimeInterval) {
        spans.removeAll { now - $0.startTime + Self.epsilon >= fadeDuration }
    }

    private mutating func compactExcessSpans(limit: Int) {
        guard spans.count > limit else { return }
        let overflow = spans.count - limit
        spans.removeFirst(overflow)
    }

    private static func commonCharacterPrefixCount(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        var leftIdx = lhs.startIndex
        var rightIdx = rhs.startIndex
        while leftIdx < lhs.endIndex, rightIdx < rhs.endIndex, lhs[leftIdx] == rhs[rightIdx] {
            count += 1
            leftIdx = lhs.index(after: leftIdx)
            rightIdx = rhs.index(after: rightIdx)
        }
        return count
    }

    private static func boundedWordClusters(in text: String, from offset: Int, limit: Int) -> [Range<Int>] {
        let chars = Array(text)
        guard offset < chars.count else { return [] }
        var clusters: [Range<Int>] = []
        var cursor = offset
        while cursor < chars.count {
            let start = cursor
            while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
            while cursor < chars.count, !chars[cursor].isWhitespace { cursor += 1 }
            if cursor > start { clusters.append(start..<cursor) }
        }
        guard clusters.count > limit, limit > 1 else { return clusters }
        var bounded = Array(clusters.prefix(limit - 1))
        let tailStart = clusters[limit - 1].lowerBound
        bounded.append(tailStart..<chars.count)
        return bounded
    }
}

struct StreamingFadeAttribute: TextAttribute, Hashable, Sendable {
    let startTime: TimeInterval
    let duration: TimeInterval
}

struct StreamingFadeTextRenderer: TextRenderer {
    let now: TimeInterval

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                if let fade = run[StreamingFadeAttribute.self] {
                    let progress = min(1, max(0, (now - fade.startTime) / fade.duration))
                    var faded = context
                    faded.opacity = progress
                    faded.draw(run)
                } else {
                    context.draw(run)
                }
            }
        }
    }
}

struct StreamingRevealText: View {
    let blockID: ChatMarkdownElement.ElementID
    let text: AttributedString
    let isLive: Bool
    let resetToken: Int
    let presentation: ChatMarkdownPresentation

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.scenePhase) private var scenePhase
    @State private var precomposedText: Text?
    @State private var isAnimating = false
    @State private var settleTask: Task<Void, Never>?

    private var bypassFade: Bool { !isLive || reduceMotion || voiceOverEnabled || scenePhase != .active }

    var body: some View {
        Group {
            if bypassFade || !isAnimating, let plain = Optional(text) {
                Text(plain).textSelection(.enabled)
            } else if let precomposedText {
                TimelineView(.animation) { context in
                    precomposedText
                        .textRenderer(StreamingFadeTextRenderer(now: context.date.timeIntervalSinceReferenceDate))
                }
            } else {
                Text(text).textSelection(.enabled)
            }
        }
        .onAppear { syncReveal() }
        .onChange(of: text) { _, _ in syncReveal() }
        .onChange(of: bypassFade) { _, bypass in
            if bypass { settleImmediately() }
        }
        .onChange(of: resetToken) { _, _ in
            syncReveal()
        }
        .onDisappear {
            settleTask?.cancel()
            settleTask = nil
            isAnimating = false
            precomposedText = nil
        }
    }

    private func syncReveal() {
        let plain = String(text.characters)
        if bypassFade {
            settleImmediately()
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        let activeSpans = presentation.advanceRevealClock(blockID: blockID, renderedText: plain, at: now)
        guard !activeSpans.isEmpty, let finishTime = presentation.revealFinishTime(blockID: blockID, at: now) else {
            settleImmediately()
            return
        }
        precomposedText = composeText(spans: activeSpans)
        isAnimating = true
        settleTask?.cancel()
        let remaining = max(0.01, finishTime - now)
        settleTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(remaining + 0.01)) } catch { return }
            guard !Task.isCancelled else { return }
            isAnimating = false
            precomposedText = nil
        }
    }

    private func settleImmediately() {
        settleTask?.cancel()
        settleTask = nil
        presentation.settleRevealClock(blockID: blockID, renderedText: String(text.characters))
        isAnimating = false
        precomposedText = nil
    }

    /// Single-pass O(n) precomposition of attributed text into one `Text` with per-span fade attributes.
    private func composeText(spans: [StreamingRevealClock.Span]) -> Text {
        let chars = text.characters
        let total = chars.count
        var segments: [Text] = []
        var cursorOffset = 0
        var cursorIndex = text.startIndex

        func advanceIndex(to targetOffset: Int) -> AttributedString.Index {
            let delta = max(0, targetOffset - cursorOffset)
            if delta > 0 {
                cursorIndex = chars.index(cursorIndex, offsetBy: delta)
                cursorOffset = targetOffset
            }
            return cursorIndex
        }

        for span in spans {
            let start = min(total, max(cursorOffset, span.range.lowerBound))
            let end = min(total, max(start, span.range.upperBound))
            if start > cursorOffset {
                let sliceStart = cursorIndex
                let sliceEnd = advanceIndex(to: start)
                segments.append(Text(AttributedString(text[sliceStart..<sliceEnd])))
            }
            if end > start {
                let sliceStart = cursorIndex
                let sliceEnd = advanceIndex(to: end)
                let attr = StreamingFadeAttribute(
                    startTime: span.startTime, duration: presentation.revealFadeDuration
                )
                segments.append(Text(AttributedString(text[sliceStart..<sliceEnd])).customAttribute(attr))
            }
        }
        if cursorOffset < total {
            segments.append(Text(AttributedString(text[cursorIndex..<text.endIndex])))
        }
        return segments.reduce(Text("")) { combined, part in Text("\(combined)\(part)") }
    }
}
