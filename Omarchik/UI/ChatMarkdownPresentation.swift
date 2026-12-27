import Foundation
import Observation

struct ChatMarkdownStreamContext: Equatable, Sendable {
    let turnID: String
    let replaceRevision: Int
    let stepRevision: Int?
    let isLive: Bool

    init(turnID: String, replaceRevision: Int, stepRevision: Int? = nil, isLive: Bool) {
        self.turnID = turnID
        self.replaceRevision = replaceRevision
        self.stepRevision = stepRevision
        self.isLive = isLive
    }
}

@MainActor
@Observable
final class ChatMarkdownPresentation {
    private struct ParseRequest {
        let source: ChatMarkdownSource
        let forceFullParse: Bool
        let isSettled: Bool
        let generation: Int
    }

    private struct FilteredCacheKey: Equatable {
        let source: ChatMarkdownSource
        let isLive: Bool
        let flushedMinUTF8: Int
    }

    private(set) var elements: [ChatMarkdownElement] = []
    private(set) var displayedSource: ChatMarkdownSource?
    private(set) var displayedIsSettled = false
    private(set) var resetToken = 0

    @ObservationIgnored private var latestSource: ChatMarkdownSource?
    @ObservationIgnored private var latestRawSource: ChatMarkdownSource?
    @ObservationIgnored private var lastContext: ChatMarkdownStreamContext?
    @ObservationIgnored private var lastTurnID: String?
    @ObservationIgnored private var lastStepRevision: Int?
    @ObservationIgnored private var lineage = 0
    @ObservationIgnored private var parseGeneration = 0
    @ObservationIgnored private var settledGeneration: Int?
    @ObservationIgnored private var deferredFirstPrefix = false
    @ObservationIgnored private var flushedMinUTF8 = 0
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var flushTaskIsLink = false
    @ObservationIgnored private var cachedFiltered: (key: FilteredCacheKey, output: StreamingMarkdownBuffer.Output)?
    @ObservationIgnored private var revealClocks: [ChatMarkdownElement.ElementID: StreamingRevealClock] = [:]

    @ObservationIgnored private var requested: ParseRequest?
    @ObservationIgnored private var worker: Task<Void, Never>?
    private let flushDelay: Duration
    private let linkFlushDelay: Duration
    private let flushSleep: @Sendable (Duration) async throws -> Void
    private let parse:
        @Sendable (
            ChatMarkdownSource, Bool, (ChatMarkdownSource, [ChatMarkdownElement])?
        ) async -> [ChatMarkdownElement]

    init(
        flushDelay: Duration = .milliseconds(180),
        linkFlushDelay: Duration = .milliseconds(1_500),
        flushSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        parse: @escaping @Sendable (ChatMarkdownSource) async -> [ChatMarkdownElement]
    ) {
        self.flushDelay = flushDelay
        self.linkFlushDelay = linkFlushDelay
        self.flushSleep = flushSleep
        self.parse = { source, _, _ in await parse(source) }
    }

    init(
        flushDelay: Duration = .milliseconds(180),
        linkFlushDelay: Duration = .milliseconds(1_500),
        flushSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.flushDelay = flushDelay
        self.linkFlushDelay = linkFlushDelay
        self.flushSleep = flushSleep
        self.parse = { source, authoritative, previous in
            await ChatMarkdownParser.shared.parse(source, authoritative: authoritative, previous: previous)
        }
    }

    var revealFadeDuration: TimeInterval { 0.14 }

    func advanceRevealClock(
        blockID: ChatMarkdownElement.ElementID, renderedText: String, at now: TimeInterval
    ) -> [StreamingRevealClock.Span] {
        var clock = revealClocks[blockID] ?? StreamingRevealClock()
        clock.update(renderedText: renderedText, at: now)
        revealClocks[blockID] = clock
        return clock.activeSpans(at: now)
    }

    func revealFinishTime(blockID: ChatMarkdownElement.ElementID, at now: TimeInterval) -> TimeInterval? {
        revealClocks[blockID]?.latestFinishTime(at: now)
    }

    func settleRevealClock(blockID: ChatMarkdownElement.ElementID, renderedText: String) {
        var clock = revealClocks[blockID] ?? StreamingRevealClock()
        clock.settleAll(renderedText: renderedText)
        revealClocks[blockID] = clock
    }

    func elements(for source: ChatMarkdownSource, context: ChatMarkdownStreamContext? = nil) -> [ChatMarkdownElement]? {
        let currentDisplayed = displayedSource
        let currentElements = elements
        _ = resetToken
        let effective = ChatMarkdownSource(text: effectiveOutput(for: source, context: context).visibleText)
        if let ctx = context {
            if isTurnChanged(for: ctx) || isStepChanged(for: ctx) { return nil }
            if let currentDisplayed, effective.extends(currentDisplayed) {
                return !currentElements.isEmpty || effective == currentDisplayed ? currentElements : nil
            }
            return !source.text.isEmpty && !currentElements.isEmpty ? currentElements : nil
        }
        guard let currentDisplayed, effective.extends(currentDisplayed) else { return nil }
        return !currentElements.isEmpty || effective == currentDisplayed ? currentElements : nil
    }

    func submit(_ source: ChatMarkdownSource, context: ChatMarkdownStreamContext? = nil) {
        let turnChanged = context.map(isTurnChanged(for:)) ?? false
        let stepChanged = context.map { !turnChanged && isStepChanged(for: $0) } ?? false
        let replaceChanged =
            context.flatMap { ctx in lastContext.map { !turnChanged && ctx.replaceRevision != $0.replaceRevision } }
            ?? false
        let isSettled = context?.isLive == false || (lastContext?.isLive == true && context == nil)
        let rawChanged = latestRawSource != source
        updateTrackedContext(context, turnChanged: turnChanged)
        latestRawSource = source

        if context != nil, source.text.isEmpty {
            resetForLineageBreak(clearClocks: true)
            latestSource = nil
            cancelPendingWork()
            return
        }
        if turnChanged || stepChanged || replaceChanged || isSettled {
            flushedMinUTF8 = 0
            cancelFlushTimer()
        }

        let filtered = effectiveOutput(for: source, context: context)
        let target = ChatMarkdownSource(text: filtered.visibleText)
        let diverges = latestSource.map { !target.extends($0) } ?? false
        let forceFullParse = context == nil || isSettled || turnChanged || stepChanged || replaceChanged || diverges
        applyLineageTransition(
            hasContext: context != nil, resetStep: turnChanged || stepChanged,
            replaceChanged: replaceChanged, diverges: diverges, isSettled: isSettled
        )
        updateFlushSchedule(
            filtered: filtered, isSettled: isSettled, isLive: context?.isLive == true, rawChanged: rawChanged
        )
        let effectiveForceFull = forceFullParse || (requested?.forceFullParse == true)
        if target == displayedSource, !isSettled || displayedIsSettled, !effectiveForceFull, requested == nil {
            latestSource = target
            return
        }
        enqueueParse(target: target, forceFullParse: effectiveForceFull, isSettled: isSettled)
    }

    func resetForEmptyClear() {
        cancelPendingWork()
        resetForLineageBreak(clearClocks: true)
        latestSource = nil
        latestRawSource = nil
        lastContext = nil
        lastTurnID = nil
        lastStepRevision = nil
    }

    func cancelPendingWork() {
        cancelFlushTimer()
        worker?.cancel()
        worker = nil
        requested = nil
    }

    func cancel() {
        cancelPendingWork()
    }

    private func isTurnChanged(for context: ChatMarkdownStreamContext) -> Bool {
        guard let lastTurnID else { return false }
        return context.turnID != lastTurnID
    }

    private func isStepChanged(for context: ChatMarkdownStreamContext) -> Bool {
        guard let incomingStep = context.stepRevision, let activeStep = lastStepRevision else { return false }
        return incomingStep != activeStep
    }

    private func updateTrackedContext(_ context: ChatMarkdownStreamContext?, turnChanged: Bool) {
        lastContext = context
        guard let context else { return }
        if turnChanged {
            lastTurnID = context.turnID
            lastStepRevision = context.stepRevision
            return
        }
        if lastTurnID == nil { lastTurnID = context.turnID }
        if let incomingStep = context.stepRevision { lastStepRevision = incomingStep }
    }

    private func applyLineageTransition(
        hasContext: Bool, resetStep: Bool, replaceChanged: Bool, diverges: Bool, isSettled: Bool
    ) {
        if resetStep {
            resetForLineageBreak(clearClocks: true)
        } else if diverges {
            if hasContext, !elements.isEmpty {
                retainDisplayAcrossRewrite(isSettled: isSettled)
            } else {
                resetForLineageBreak(clearClocks: false)
            }
        } else if replaceChanged, !isSettled {
            settledGeneration = nil
            displayedIsSettled = false
        }
    }

    private func retainDisplayAcrossRewrite(isSettled: Bool) {
        lineage += 1
        deferredFirstPrefix = false
        flushedMinUTF8 = 0
        cachedFiltered = nil
        cancelFlushTimer()
        if !isSettled {
            settledGeneration = nil
            displayedIsSettled = false
        }
    }

    private func enqueueParse(target: ChatMarkdownSource, forceFullParse: Bool, isSettled: Bool) {
        latestSource = target
        parseGeneration += 1
        if isSettled { settledGeneration = parseGeneration }
        requested = ParseRequest(
            source: target, forceFullParse: forceFullParse, isSettled: isSettled, generation: parseGeneration
        )
        if worker == nil {
            worker = Task { [weak self] in await self?.render() }
        }
    }

    private func resetForLineageBreak(clearClocks: Bool) {
        lineage += 1
        resetToken += 1
        deferredFirstPrefix = false
        flushedMinUTF8 = 0
        settledGeneration = nil
        displayedSource = nil
        displayedIsSettled = false
        elements = []
        cachedFiltered = nil
        if clearClocks { revealClocks.removeAll() }
        cancelFlushTimer()
    }

    private func updateFlushSchedule(
        filtered: StreamingMarkdownBuffer.Output, isSettled: Bool, isLive: Bool, rawChanged: Bool
    ) {
        if isSettled || !isLive || !filtered.hasOpenToken {
            cancelFlushTimer()
            flushedMinUTF8 = 0
        } else if filtered.hasWithheldTail {
            if filtered.isWithholdingLinkDestination {
                if flushTask == nil || !flushTaskIsLink || rawChanged {
                    cancelFlushTimer()
                    scheduleFlushTimer(lineage: lineage, isLink: true)
                }
            } else if flushTask == nil || flushTaskIsLink {
                cancelFlushTimer()
                scheduleFlushTimer(lineage: lineage, isLink: false)
            }
        } else if flushTask != nil {
            cancelFlushTimer()
        }
    }

    private func effectiveOutput(
        for raw: ChatMarkdownSource, context: ChatMarkdownStreamContext?
    ) -> StreamingMarkdownBuffer.Output {
        guard let context, context.isLive else {
            return StreamingMarkdownBuffer.Output(visibleText: raw.text, hasWithheldTail: false, hasOpenToken: false)
        }
        let key = FilteredCacheKey(source: raw, isLive: true, flushedMinUTF8: flushedMinUTF8)
        if let cached = cachedFiltered, cached.key == key { return cached.output }
        let output = StreamingMarkdownBuffer.filter(
            raw.text, isLive: true, forceFlush: false, minVisibleUTF8: flushedMinUTF8
        )
        cachedFiltered = (key, output)
        return output
    }

    private func scheduleFlushTimer(lineage expectedLineage: Int, isLink: Bool) {
        let delay = isLink ? linkFlushDelay : flushDelay
        let sleep = flushSleep
        flushTaskIsLink = isLink
        flushTask = Task { @MainActor [weak self] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled, self.lineage == expectedLineage,
                self.lastContext?.isLive == true, let raw = self.latestRawSource
            else { return }
            self.flushTask = nil
            self.flushTaskIsLink = false
            self.flushedMinUTF8 = max(self.flushedMinUTF8, raw.text.utf8.count)
            self.submit(raw, context: self.lastContext)
        }
    }

    private func cancelFlushTimer() {
        flushTask?.cancel()
        flushTask = nil
        flushTaskIsLink = false
    }

    private func render() async {
        while !Task.isCancelled, let req = requested {
            let revision = lineage
            let previous: (ChatMarkdownSource, [ChatMarkdownElement])? =
                if !req.forceFullParse, let displayedSource, !elements.isEmpty, req.source.extends(displayedSource) {
                    (displayedSource, elements)
                } else {
                    nil
                }
            requested = nil
            let parsed = await parse(req.source, req.forceFullParse, previous)
            guard !Task.isCancelled else { return }
            let allowedBySettle = settledGeneration.map { req.generation >= $0 } ?? true
            if revision == lineage, allowedBySettle {
                publish(parsed, for: req)
            }
            if lastContext?.isLive == false, requested != nil { continue }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
        }
        if !Task.isCancelled { worker = nil }
    }

    private func publish(_ parsed: [ChatMarkdownElement], for req: ParseRequest) {
        if requested != nil, displayedSource == nil, !deferredFirstPrefix, !req.isSettled {
            deferredFirstPrefix = true
            return
        }
        elements = parsed
        displayedSource = req.source
        displayedIsSettled = req.isSettled
    }
}
