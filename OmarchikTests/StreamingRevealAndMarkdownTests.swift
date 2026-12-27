import Foundation
import Testing

@testable import Omarchik

struct StreamingRevealAndMarkdownTests {
    @Test func revealClockStaggersWordsCapsBacklogPreservesPrefixAndHandlesUnicode() {
        var clock = StreamingRevealClock(fadeDuration: 0.2, wordStagger: 0.03, maxBacklog: 0.5)

        // Multi-word burst staggers across words with bounded span count and backlog <= 0.5s.
        let burst = (0..<30).map { "w\($0)" }.joined(separator: " ")
        clock.update(renderedText: burst, at: 1.0)
        #expect(clock.spans.count == StreamingRevealClock.maxAnimatedClusters)
        #expect(clock.spans.first?.startTime == 1.0)
        #expect((clock.spans.last?.startTime ?? 0) <= 1.5 + 1e-9)
        #expect((clock.spans.last?.startTime ?? 0) > 1.0)

        // Same-length replacement updates divergent tail while preserving common prefix.
        var replaceClock = StreamingRevealClock(fadeDuration: 0.2, wordStagger: 0.03, maxBacklog: 0.5)
        replaceClock.settleAll(renderedText: "Hello world")
        replaceClock.update(renderedText: "Hello there", at: 2.0)
        #expect(replaceClock.opacity(forCharacterIndex: 0, at: 2.0) == 1.0)
        #expect(replaceClock.opacity(forCharacterIndex: 6, at: 2.0) == 0.0)
        #expect(replaceClock.opacity(forCharacterIndex: 6, at: 2.2) == 1.0)
        #expect(replaceClock.latestFinishTime(at: 2.2) == nil)

        // Emoji ZWJ, combining marks, and RTL text index by Character without splitting graphemes.
        var unicodeClock = StreamingRevealClock(fadeDuration: 0.2, wordStagger: 0.03, maxBacklog: 0.5)
        let prefix = "Café 👨‍👩‍👧‍👦 "
        let full = prefix + "مرحبا"
        unicodeClock.settleAll(renderedText: prefix)
        unicodeClock.update(renderedText: full, at: 3.0)
        #expect(unicodeClock.spans.count == 1)
        #expect(unicodeClock.spans.first?.range == prefix.count..<full.count)
    }

    @Test func streamingBufferHandlesClosedFenceOpenInlineCodeSpansAndListMarkers() {
        // Unclosed inline opener followed by content buffers from opener.
        #expect(
            StreamingMarkdownBuffer.filter("Hello **wor", isLive: true, forceFlush: false)
                == .init(visibleText: "Hello ", hasWithheldTail: true, hasOpenToken: true)
        )

        // Paired inline code (including multi-backtick spans containing a single backtick) and list markers
        // are NOT treated as unclosed delimiters.
        let inlineCode = "Run `a * b` and ``x ` y`` now"
        #expect(
            StreamingMarkdownBuffer.filter(inlineCode, isLive: true, forceFlush: false)
                == .init(visibleText: inlineCode, hasWithheldTail: false, hasOpenToken: false)
        )
        #expect(
            StreamingMarkdownBuffer.filter("Use ``x ` y", isLive: true, forceFlush: false)
                == .init(visibleText: "Use ", hasWithheldTail: true, hasOpenToken: true)
        )
        let listItem = "* item text"
        #expect(
            StreamingMarkdownBuffer.filter(listItem, isLive: true, forceFlush: false)
                == .init(visibleText: listItem, hasWithheldTail: false, hasOpenToken: false)
        )

        // Closing triple-backtick fence line is exempt from inline code filtering.
        let closedFence = "```swift\nlet x = 1\n```"
        #expect(
            StreamingMarkdownBuffer.filter(closedFence, isLive: true, forceFlush: false)
                == .init(visibleText: closedFence, hasWithheldTail: false, hasOpenToken: false)
        )

        // Incomplete link with minVisibleUTF8 preserves already-flushed prefix while reporting hasOpenToken.
        let link = "See [docs](https://example.com/path"
        #expect(
            StreamingMarkdownBuffer.filter(link, isLive: true, forceFlush: false, minVisibleUTF8: 12)
                == .init(visibleText: link, hasWithheldTail: false, hasOpenToken: true)
        )

        // Exiting a blockquote or list ends its nested fence; top-level and continued list fences stay exempt.
        #expect(
            StreamingMarkdownBuffer.filter("> ```swift\n> code\n\nHello **wor", isLive: true, forceFlush: false)
                == .init(visibleText: "> ```swift\n> code\n\nHello ", hasWithheldTail: true, hasOpenToken: true)
        )
        #expect(
            StreamingMarkdownBuffer.filter("- ```swift\n  code\n\nHello **wor", isLive: true, forceFlush: false)
                == .init(visibleText: "- ```swift\n  code\n\nHello ", hasWithheldTail: true, hasOpenToken: true)
        )
        let listStillOpen = "- ```swift\n  code\n\n  **still code"
        #expect(
            StreamingMarkdownBuffer.filter(listStillOpen, isLive: true, forceFlush: false)
                == .init(visibleText: listStillOpen, hasWithheldTail: false, hasOpenToken: false)
        )
        let topLevelOpen = "```swift\ncode\n\nHello **wor"
        #expect(
            StreamingMarkdownBuffer.filter(topLevelOpen, isLive: true, forceFlush: false)
                == .init(visibleText: topLevelOpen, hasWithheldTail: false, hasOpenToken: false)
        )
    }

    @Test func streamingBufferScansParagraphAcrossLinesAndInspectsLinkDestinationsOnly() {
        // Inline code and emphasis spanning soft-wrapped paragraph lines preserve opening state cleanly.
        let multilineCode = "Use `hello\nworld` now"
        #expect(
            StreamingMarkdownBuffer.filter(multilineCode, isLive: true, forceFlush: false)
                == .init(visibleText: multilineCode, hasWithheldTail: false, hasOpenToken: false)
        )
        #expect(
            StreamingMarkdownBuffer.filter("Use `hello\nworld", isLive: true, forceFlush: false)
                == .init(visibleText: "Use ", hasWithheldTail: true, hasOpenToken: true)
        )
        let quotedCode = "> Use `hello\n> world` now"
        #expect(
            StreamingMarkdownBuffer.filter(quotedCode, isLive: true, forceFlush: false)
                == .init(visibleText: quotedCode, hasWithheldTail: false, hasOpenToken: false)
        )
        // Blank line resets paragraph state so earlier unclosed tokens do not leak across paragraphs.
        let afterBlank = "Earlier `open\n\nClean paragraph"
        #expect(
            StreamingMarkdownBuffer.filter(afterBlank, isLive: true, forceFlush: false)
                == .init(visibleText: afterBlank, hasWithheldTail: false, hasOpenToken: false)
        )

        // Parentheses in link labels, balanced parens in destinations, and escaped parens do not falsely close links.
        let linkHold: (String) -> StreamingMarkdownBuffer.Output = {
            .init(visibleText: $0, hasWithheldTail: true, hasOpenToken: true, isWithholdingLinkDestination: true)
        }
        let clean: (String) -> StreamingMarkdownBuffer.Output = {
            .init(visibleText: $0, hasWithheldTail: false, hasOpenToken: false)
        }
        for (raw, visible) in [
            ("Call [f()](https://example.com", "Call "),
            ("See [wiki](https://en.example.org/A_(b)", "See "),
            (#"See [esc](https://example.com/\)"#, "See ")
        ] {
            #expect(StreamingMarkdownBuffer.filter(raw, isLive: true, forceFlush: false) == linkHold(visible))
        }
        for complete in [
            "Call [f()](https://example.com)",
            "See [wiki](https://en.example.org/A_(b))",
            #"See [esc](https://example.com/\))"#
        ] {
            #expect(StreamingMarkdownBuffer.filter(complete, isLive: true, forceFlush: false) == clean(complete))
        }
    }

    @Test func streamingBufferWithholdsNestedAndQueryBracketLinks() {
        let holdSee = StreamingMarkdownBuffer.Output(
            visibleText: "See ", hasWithheldTail: true, hasOpenToken: true, isWithholdingLinkDestination: true
        )
        // Nested brackets withhold from the outer `[` and release cleanly once closed.
        #expect(
            StreamingMarkdownBuffer.filter("See [[1]](https://example.com", isLive: true, forceFlush: false) == holdSee
        )
        let closedNested = "See [[1]](https://example.com) ok"
        #expect(
            StreamingMarkdownBuffer.filter(closedNested, isLive: true, forceFlush: false)
                == .init(visibleText: closedNested, hasWithheldTail: false, hasOpenToken: false)
        )

        // Query brackets inside an active URL do not overwrite the link opener; completed URLs skip past `)`.
        #expect(
            StreamingMarkdownBuffer.filter("See [x](https://ex.com?filter[0]=1", isLive: true, forceFlush: false)
                == holdSee
        )
        #expect(
            StreamingMarkdownBuffer.filter(
                "See [x](https://ex.com?filter[0]=1) and [y](https://ex.com", isLive: true, forceFlush: false
            )
                == .init(
                    visibleText: "See [x](https://ex.com?filter[0]=1) and ", hasWithheldTail: true, hasOpenToken: true,
                    isWithholdingLinkDestination: true
                )
        )

        // Active URL inside an earlier open delimiter still reports link-destination hold; whitespace drops it.
        #expect(
            StreamingMarkdownBuffer.filter("See **bold [doc](https://example.com", isLive: true, forceFlush: false)
                == holdSee
        )
        #expect(
            StreamingMarkdownBuffer.filter("See [doc](not a url", isLive: true, forceFlush: false)
                == .init(visibleText: "See ", hasWithheldTail: true, hasOpenToken: true)
        )
    }

    @Test func incrementalParseMatchesFullParseIncludingNestedReferenceAndAuthoritativeCache() async throws {
        let parser = ChatMarkdownParser()
        let first = "First paragraph.\n\nSecond paragraph."
        let grown = first + " Continued.\n\n> Quoted line\n\n| A | B |\n|---|---|\n| 1 | 2 |"
        let firstElements = await parser.parse(.init(text: first), authoritative: false)
        let incremental = await parser.parse(
            .init(text: grown), authoritative: false, previous: (.init(text: first), firstElements)
        )
        let full = await ChatMarkdownParser().parse(.init(text: grown), authoritative: true)
        #expect(incremental == full)

        // Nested reference definition inside a blockquote resolves earlier reference via full parse fallback.
        let refFirst = "See [x][d].\n\nBody."
        let refSecond = refFirst + "\n\n> [d]: https://example.com"
        let refInitial = await parser.parse(.init(text: refFirst), authoritative: false)
        let refInc = await parser.parse(
            .init(text: refSecond), authoritative: false, previous: (.init(text: refFirst), refInitial)
        )
        let refFull = await ChatMarkdownParser().parse(.init(text: refSecond), authoritative: true)
        #expect(refInc == refFull)

        // Multiline reference link definition resolves earlier reference via full parse fallback.
        let multiFirst = "See [x][a b].\n\nBody."
        let multiSecond = multiFirst + "\n\n[a\nb]: https://example.com"
        let multiInitial = await parser.parse(.init(text: multiFirst), authoritative: false)
        let multiInc = await parser.parse(
            .init(text: multiSecond), authoritative: false, previous: (.init(text: multiFirst), multiInitial)
        )
        let multiFull = await ChatMarkdownParser().parse(.init(text: multiSecond), authoritative: true)
        #expect(multiInc == multiFull)
    }

    @Test func fenceClassifierHandlesFourBacktickTildeListNestedAndIndentedCode() async throws {
        let parser = ChatMarkdownParser()
        let openFour = await parser.parse(.init(text: "Intro.\n\n````swift\nlet value = 1  \n```"))
        let closedFour = await parser.parse(.init(text: "Intro.\n\n````swift\nlet value = 1  \n```\n\n````\n\nDone."))
        #expect(openFour.last?.isClosedFence == false)
        #expect(closedFour.dropFirst().first?.isClosedFence == true)

        let listOpen = await parser.parse(.init(text: "- ```swift\n  let x = 1"))
        if case .list(let items) = listOpen.first?.kind {
            #expect(items.first?.blocks.first?.isClosedFence == false)
        } else {
            Issue.record("Expected list-nested open code block")
        }

        let indented = await parser.parse(.init(text: "    let indented = 1"))
        #expect(indented.first?.isClosedFence == true)

        // List-like and quote-like code lines inside a top-level fence must NOT close it.
        let listLikeInside = "```markdown\n- ```\n**still code"
        let parsedListLike = await parser.parse(.init(text: listLikeInside))
        #expect(parsedListLike.first?.isClosedFence == false)
        #expect(
            StreamingMarkdownBuffer.filter(listLikeInside, isLive: true, forceFlush: false)
                == .init(visibleText: listLikeInside, hasWithheldTail: false, hasOpenToken: false)
        )

        let quoteLikeInside = "```markdown\n> ```"
        #expect((await parser.parse(.init(text: quoteLikeInside))).first?.isClosedFence == false)
        let thenClosed = "```markdown\n- ```\n> ```\n```"
        #expect((await parser.parse(.init(text: thenClosed))).first?.isClosedFence == true)

        let listClosed = await parser.parse(.init(text: "- ```swift\n  let x = 1\n  ```"))
        if case .list(let items) = listClosed.first?.kind {
            #expect(items.first?.blocks.first?.isClosedFence == true)
        } else {
            Issue.record("Expected closed list-nested code block")
        }

        // Tab after blockquote marker for both open and closed fences.
        let tabbedQuoteOpen = await parser.parse(.init(text: ">\t```swift\n>\tlet x = 1"))
        if case .quote(let blocks) = tabbedQuoteOpen.first?.kind {
            #expect(blocks.first?.isClosedFence == false)
        } else {
            Issue.record("Expected open tabbed-quote code block")
        }
        let spaceOpenTabClose = await parser.parse(.init(text: "> ```swift\n> let x = 1\n>\t```"))
        if case .quote(let blocks) = spaceOpenTabClose.first?.kind {
            #expect(blocks.first?.isClosedFence == true)
        } else {
            Issue.record("Expected closed space-opener tabbed-closer code block")
        }
    }

    @Test func fenceClassifierExpandsListMarkerTabsToVisualColumns() async throws {
        let parser = ChatMarkdownParser()
        // Tab after list marker expands to visual column 4: 2-space closer does not close, 4-space closer does.
        let tabListUnderIndented = await parser.parse(.init(text: "-\t```swift\n\tlet x = 1\n  ```"))
        if case .list(let items) = tabListUnderIndented.first?.kind {
            #expect(items.first?.blocks.first?.isClosedFence == false)
        } else {
            Issue.record("Expected open tabbed-list code block when closer has only 2 spaces")
        }
        let tabListClosed = await parser.parse(.init(text: "-\t```swift\n\tlet x = 1\n    ```"))
        if case .list(let items) = tabListClosed.first?.kind {
            #expect(items.first?.blocks.first?.isClosedFence == true)
        } else {
            Issue.record("Expected closed tabbed-list code block at visual column 4")
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func presentationHandlesPostReplaceDeadlineAndTerminal() async throws {
        let presentation = ChatMarkdownPresentation(flushDelay: .milliseconds(45), linkFlushDelay: .milliseconds(180))
        defer { presentation.cancel() }
        let liveR0 = ChatMarkdownStreamContext(turnID: "t1", replaceRevision: 0, isLive: true)

        // 1. Regular unclosed inline delimiter flushes on flushDelay and stays monotonic across appends.
        presentation.submit(.init(text: "See **wor"), context: liveR0)
        try await Task.sleep(for: .milliseconds(25))
        let midSource = ChatMarkdownSource(text: "See **world")
        presentation.submit(midSource, context: liveR0)
        try await waitUntil { presentation.displayedSource == midSource }
        #expect(presentation.elements(for: midSource, context: liveR0) != nil)
        let extSource = ChatMarkdownSource(text: "See **world!")
        presentation.submit(extSource, context: liveR0)
        try await waitUntil { presentation.displayedSource == extSource }
        #expect(presentation.elements(for: extSource, context: liveR0) != nil)

        // 2. Live replacement (r0 -> r1) preserves compatible prefix AND allows subsequent r1 appends before final.
        let liveR1 = ChatMarkdownStreamContext(turnID: "t1", replaceRevision: 1, isLive: true)
        let repSource = ChatMarkdownSource(text: "See **world!** ok")
        presentation.submit(repSource, context: liveR1)
        try await waitUntil { presentation.displayedSource == repSource }
        let afterRep = ChatMarkdownSource(text: "See **world!** ok more")
        presentation.submit(afterRep, context: liveR1)
        try await waitUntil { presentation.displayedSource == afterRep }
        #expect(!presentation.displayedIsSettled)

        // 3. Same-turn divergent replacement preserves settled block clock prefix and fades only new suffix.
        let firstBlockID = try #require(presentation.elements.first?.id)
        presentation.settleRevealClock(blockID: firstBlockID, renderedText: "Hello world")
        let liveR2 = ChatMarkdownStreamContext(turnID: "t1", replaceRevision: 2, isLive: true)
        let divergent = ChatMarkdownSource(text: "Hello there")
        presentation.submit(divergent, context: liveR2)
        try await waitUntil { presentation.displayedSource == divergent }
        let spans = presentation.advanceRevealClock(blockID: firstBlockID, renderedText: "Hello there", at: 5.0)
        #expect(spans.count == 1 && spans.first?.range == 6..<11)

        // 4. Same-source terminal transition runs authoritative settled parse.
        let finalCtx = ChatMarkdownStreamContext(turnID: "t1", replaceRevision: 2, isLive: false)
        presentation.submit(divergent, context: finalCtx)
        try await waitUntil { presentation.displayedIsSettled }
        #expect(presentation.displayedSource == divergent)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func presentationHoldsLinkURLAndDowngradesToFlushDelay() async throws {
        let live = ChatMarkdownStreamContext(turnID: "t-link", replaceRevision: 0, isLive: true)
        let linkClock = ControlledFlushClock()
        let presentation = ChatMarkdownPresentation(
            flushDelay: .milliseconds(45), linkFlushDelay: .milliseconds(180), flushSleep: linkClock.sleep
        )
        defer {
            presentation.cancel()
            linkClock.cancelAll()
        }

        // Active URL deltas cancel and reschedule the idle-only linkFlushDelay timer, then flush once idle fires.
        let prefix = ChatMarkdownSource(text: "See ")
        presentation.submit(.init(text: "See [doc](https://a"), context: live)
        try await waitUntil { presentation.displayedSource == prefix && linkClock.scheduledDelays.count == 1 }
        #expect(linkClock.scheduledDelays == [.milliseconds(180)])
        for (idx, suffix) in ["ab", "abc", "abcd"].enumerated() {
            presentation.submit(.init(text: "See [doc](https://\(suffix)"), context: live)
            try await waitUntil { linkClock.scheduledDelays.count == idx + 2 && linkClock.activeCount == 1 }
            #expect(presentation.displayedSource == prefix && linkClock.cancelledCount == idx + 1)
        }
        #expect(linkClock.scheduledDelays == Array(repeating: .milliseconds(180), count: 4))
        linkClock.fireLatest()
        let stalled = ChatMarkdownSource(text: "See [doc](https://abcd")
        try await waitUntil { presentation.displayedSource == stalled }

        // Dropping link-destination hold while an earlier `**` stays open cancels 5 s and schedules 45 ms.
        let downgradeClock = ControlledFlushClock()
        let downgrade = ChatMarkdownPresentation(
            flushDelay: .milliseconds(45), linkFlushDelay: .seconds(5), flushSleep: downgradeClock.sleep
        )
        defer {
            downgrade.cancel()
            downgradeClock.cancelAll()
        }
        downgrade.submit(.init(text: "See **bold [doc](https://a"), context: live)
        try await waitUntil { downgrade.displayedSource == prefix && downgradeClock.scheduledDelays == [.seconds(5)] }
        let stillBold = ChatMarkdownSource(text: "See **bold [doc](https://a) still")
        downgrade.submit(stillBold, context: live)
        try await waitUntil {
            downgradeClock.scheduledDelays == [.seconds(5), .milliseconds(45)]
                && downgradeClock.cancelledCount == 1 && downgradeClock.activeCount == 1
        }
        downgradeClock.fireLatest()
        try await waitUntil { downgrade.displayedSource == stillBold }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
