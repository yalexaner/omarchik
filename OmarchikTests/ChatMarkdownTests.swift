import Foundation
import Synchronization
import Testing

@testable import Omarchik

struct ChatMarkdownTests {
    @Test func parsesTablesWithAlignmentAndStyledCells() async throws {
        let blocks = await parse(
            """
            | **Name** | Center | Number |
            | :--- | :---: | ---: |
            | *One* | [Docs](https://example.com) | `12` |
            """)
        let element = try #require(blocks.first)
        guard case .table(let table) = element.kind else {
            Issue.record("Expected a GFM table")
            return
        }
        #expect(table.header.cells.map { String($0.text.characters) } == ["Name", "Center", "Number"])
        #expect(table.header.cells.map(\.alignment) == [.left, .center, .right])
        #expect(Set(table.header.cells.map(\.id)).count == 3)
        let header = try #require(table.header.cells.first?.text)
        #expect(header.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        let row = try #require(table.rows.first)
        #expect(row.cells.map(\.alignment) == [.left, .center, .right])
        #expect(row.cells.contains { $0.text.runs.contains { $0.link == URL(string: "https://example.com") } })
        #expect(row.cells.contains { $0.text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true } })
    }

    @Test func parsesMultilineTaskListsNestedFencesAndQuotes() async throws {
        let blocks = await parse(
            """
            # Title

            3. [x] First
               continued.

               ~~~swift extra
               let value = 42
               ~~~

               > **Quoted**
               > > Nested

            4. [ ] Second

            ---

            Text with ~~strike~~ and unclosed **style.
            """)
        #expect(blocks.count == 4)
        #expect(blocks.first?.kind == .heading(level: 1, text: AttributedString("Title")))
        let list = try #require(blocks.dropFirst().first)
        guard case .list(let items) = list.kind else {
            Issue.record("Expected an ordered task list")
            return
        }
        #expect(items.map(\.marker) == ["3.", "4."])
        #expect(items.map(\.checked) == [true, false])
        let first = try #require(items.first)
        #expect(first.blocks.first?.kind == .paragraph(AttributedString("First\ncontinued.")))
        #expect(first.blocks.contains { $0.kind == .code("let value = 42", language: "swift") })
        #expect(
            first.blocks.contains { element in
                guard case .quote(let children) = element.kind else { return false }
                return children.contains { child in
                    guard case .quote(let nested) = child.kind else { return false }
                    return nested.first?.kind == .paragraph(AttributedString("Nested"))
                }
            })
        #expect(blocks.contains { $0.kind == .rule })
        if case .paragraph(let prose) = blocks.last?.kind {
            #expect(String(prose.characters) == "Text with strike and unclosed **style.")
            #expect(prose.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
        } else {
            Issue.record("Expected trailing prose")
        }
    }

    @Test func codeKeepsItsSourceIdentityAndSpacingAsFenceCloses() async throws {
        let prefix = "Intro.\n\n````swift\nlet value = 1  \n```"
        let initial = await parse(prefix)
        let complete = await parse(prefix + "\n\n````\n\nDone.")
        #expect(initial.count == 2 && complete.count == 3)
        let openFence = try #require(initial.last)
        let closedFence = try #require(complete.dropFirst().first)
        #expect(openFence.id == closedFence.id)
        #expect(openFence.kind == .code("let value = 1  \n```", language: "swift"))
        #expect(closedFence.kind == .code("let value = 1  \n```\n", language: "swift"))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func presentationDropsLateFenceParseAndIntermediatePrefix() async throws {
        let gate = LatchedGate()
        let calls = Mutex<[String]>([])
        let parser = ChatMarkdownParser()
        let presentation = ChatMarkdownPresentation { source in
            calls.withLock { $0.append(source.text) }
            if source.text == "```swift\nlet" { try? await gate.wait() }
            return await parser.parse(source)
        }
        defer {
            gate.release()
            presentation.cancel()
        }
        presentation.submit(.init(text: "```swift\nlet"))
        try await waitUntil { calls.withLock { $0.count == 1 } }
        presentation.submit(.init(text: "```swift\nlet value"))
        presentation.submit(.init(text: "```swift\nlet value = 42\n```"))
        gate.release()
        try await waitUntil { !presentation.elements.isEmpty }
        #expect(presentation.elements.first?.kind == .code("let value = 42", language: "swift"))
        #expect(calls.withLock { $0.count == 2 })
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func cancelledQueuedWorkerCannotConsumeNextAppearance() async throws {
        let presentation = ChatMarkdownPresentation()
        defer { presentation.cancel() }
        presentation.submit(.init(text: "```swift\nlet original = 1\n```"))
        let original = ChatMarkdownElement.Kind.code("let original = 1", language: "swift")
        try await waitUntil { presentation.elements.first?.kind == original }
        // End the previous appearance, then enqueue and cancel a worker before it can enter render.
        presentation.cancel()
        presentation.submit(.init(text: "```swift\nlet stale = 2\n```"))
        presentation.cancel()
        presentation.submit(.init(text: "```swift\nlet current = 3\n```"))

        let current = ChatMarkdownElement.Kind.code("let current = 3", language: "swift")
        try await waitUntil { presentation.elements.first?.kind == current }
        #expect(presentation.elements.first?.kind == current)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func slowParsesAdvanceAcrossAppendsAndDropDivergentContent() async throws {
        let inputs = ["A", "A B", "A B C", "A B C D"]
        let gates = Dictionary(uniqueKeysWithValues: inputs.dropFirst().map { ($0, LatchedGate()) })
        let calls = Mutex<[String]>([])
        let presentation = ChatMarkdownPresentation { source in
            calls.withLock { $0.append(source.text) }
            try? await gates[source.text]?.wait()
            return await ChatMarkdownParser.shared.parse(source)
        }
        defer {
            presentation.cancel()
            for gate in gates.values { gate.release() }
        }

        presentation.submit(.init(text: inputs[0]))
        try await waitUntil { presentation.displayedSource?.text == inputs[0] }
        presentation.submit(.init(text: inputs[1]))
        for index in 1...2 {
            let parsing = inputs[index]
            try await waitUntil { calls.withLock { $0.contains(parsing) } }
            presentation.submit(.init(text: inputs[index + 1]))
            gates[parsing]?.release()
            try await waitUntil { presentation.displayedSource?.text == parsing }
        }
        try await waitUntil { calls.withLock { $0.contains(inputs[3]) } }
        let final = ChatMarkdownSource(text: "```swift\nlet final = 4  \n```")
        #expect(presentation.elements(for: final) == nil)
        presentation.submit(final)
        #expect(presentation.elements.isEmpty)
        gates[inputs[3]]?.release()
        try await waitUntil { presentation.displayedSource == final }
        #expect(presentation.elements.first?.kind == .code("let final = 4  ", language: "swift"))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func firstFormattedPrefixPublishesDuringContinuousAppends() async throws {
        let first = "*one*"
        let second = first + " two"
        let third = second + " three"
        let entered = Mutex<[String]>([])
        let gates = Dictionary(uniqueKeysWithValues: [first, second, third].map { ($0, LatchedGate()) })
        let presentation = ChatMarkdownPresentation { source in
            entered.withLock { $0.append(source.text) }
            try? await gates[source.text]?.wait()
            return await ChatMarkdownParser.shared.parse(source)
        }
        defer {
            presentation.cancel()
            for gate in gates.values { gate.release() }
        }

        presentation.submit(.init(text: first))
        try await waitUntil { entered.withLock { $0.contains(first) } }
        presentation.submit(.init(text: second))
        gates[first]?.release()
        try await waitUntil { entered.withLock { $0.contains(second) } }
        #expect(presentation.displayedSource == nil)
        presentation.submit(.init(text: third))
        gates[second]?.release()
        try await waitUntil { entered.withLock { $0.contains(third) } }
        #expect(presentation.displayedSource?.text == second)
        #expect(presentation.elements(for: .init(text: third))?.isEmpty == false)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func exactEmptyResultIsReadyAndDoesNotMaskNewerPendingText() async throws {
        let definition = ChatMarkdownSource(text: "[docs]: https://example.com")
        let extended = ChatMarkdownSource(text: definition.text + "\n\nVisible")
        let gate = LatchedGate()
        let presentation = ChatMarkdownPresentation { source in
            if source == extended { try? await gate.wait() }
            return await ChatMarkdownParser.shared.parse(source)
        }
        defer {
            presentation.cancel()
            gate.release()
        }
        presentation.submit(definition)
        #expect(presentation.elements(for: definition) == nil)
        try await waitUntil { presentation.displayedSource == definition }
        #expect(presentation.elements(for: definition) == [])
        presentation.submit(extended)
        #expect(presentation.elements(for: extended) == nil)
        gate.release()
        try await waitUntil { presentation.displayedSource == extended }
        #expect(presentation.elements(for: extended)?.count == 1)
    }

    @Test func orderedTaskKeepsOrdinalAndUnorderedTaskKeepsCheckboxOnly() async {
        let blocks = await parse("3. [x] First\n4. Second\n\n- [ ] Bullet")
        let items = blocks.flatMap { block -> [ChatMarkdownElement.Item] in
            if case .list(let items) = block.kind { return items }
            return []
        }
        #expect(items.map(\.visibleMarker) == ["3.", "4.", nil])
        #expect(items.map(\.checked) == [true, nil, false])
    }

    @Test(arguments: ["\n", "\r", "\r\n"])
    func taskSourceCoordinatesUseOnlyCommonMarkLineEndings(_ newline: String) async {
        let blocks = await parse(["a\u{2028}b", "", "> > - [x] First"].joined(separator: newline))
        guard case .quote(let outer) = blocks.last?.kind,
            case .quote(let inner) = outer.first?.kind,
            case .list(let items) = inner.first?.kind
        else {
            Issue.record("Expected a nested task")
            return
        }
        #expect(items.first?.checked == true)
        #expect(items.first?.blocks.first?.kind == .paragraph(AttributedString("First")))
    }

    @Test func paragraphKeepsItsIDAsTextGrows() async throws {
        let first = try #require(await parse("Intro").first)
        let grown = try #require(await parse("Intro with more text").first)
        #expect(first.id == grown.id)
        #expect(first.kind != grown.kind)
        #expect(!ChatMarkdownSource(text: "e\u{301} plus").extends(.init(text: "é")))
    }

    @Test func doubleNestedQuoteContainsMultilineTaskAndFence() async throws {
        let blocks = await parse(
            """
            > > - [x] First
            > >   continued.
            > >
            > >   ~~~swift
            > >   let nested = 1
            > >   ~~~
            """)
        guard case .quote(let outer) = blocks.first?.kind,
            case .quote(let inner) = outer.first?.kind,
            case .list(let taskItems) = inner.first?.kind,
            let task = taskItems.first
        else {
            Issue.record("Expected a task inside two quote levels")
            return
        }
        #expect(task.checked == true)
        #expect(
            task.blocks.map(\.kind) == [
                .paragraph(AttributedString("First\ncontinued.")),
                .code("let nested = 1", language: "swift")
            ])
    }

    @Test func highlighterPreservesCodeAndUsesPlainFallbackForUnknownLanguage() async throws {
        let code = ChatMarkdownSource(text: "let value = 42  ")
        let styled = try #require(
            await ChatCodeHighlighter.render(.init(source: code, language: "Swift", isDark: true)))
        #expect(styled.runs.count > 1)
        #expect(String(styled.characters).utf8.elementsEqual(code.text.utf8))
        #expect(await ChatCodeHighlighter.render(.init(source: code, language: "unknown-lang", isDark: false)) == nil)
        #expect(await ChatCodeHighlighter.render(.init(source: code, language: "", isDark: false)) == nil)
    }

    private func parse(_ text: String) async -> [ChatMarkdownElement] {
        await ChatMarkdownParser.shared.parse(.init(text: text))
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { throw GatewayError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func codeCopyStateIgnoresStaleResetAndInvalidatesAcrossCodeChange() {
        var state = CodeCopyState()
        let firstNonce = state.markCopied()
        #expect(state.copied == true)

        // Second tap restarts timer; stale first expiry must not clear copied.
        let secondNonce = state.markCopied()
        #expect(secondNonce > firstNonce)
        state.expire(nonce: firstNonce)
        #expect(state.copied == true)

        // Matching latest nonce resets copied cleanly.
        state.expire(nonce: secondNonce)
        #expect(state.copied == false)

        // Code change invalidates previous nonce even if immediately re-copied.
        let beforeChange = state.markCopied()
        state.invalidateForCodeChange()
        #expect(state.copied == false)
        let afterChange = state.markCopied()
        #expect(afterChange > beforeChange)
        state.expire(nonce: beforeChange)
        #expect(state.copied == true)
        state.expire(nonce: afterChange)
        #expect(state.copied == false)
    }

    @MainActor
    @Test func markdownEvictionOnlyTargetsIdlePresentationsAndResetClearsMounted() {
        let state = ChatTranscriptUIState()
        let keys = (0..<60).map { ChatTranscriptUIState.scopedKey(rowID: "r1", child: "prose-\($0)") }
        let mounted = keys.map { state.retainMarkdownPresentation(for: $0) }
        for (index, key) in keys.enumerated() {
            #expect(state.markdownPresentation(for: key) === mounted[index])
        }
        for (index, key) in keys.enumerated() {
            state.releaseMarkdownPresentation(for: key, matching: mounted[index])
        }
        // Oldest 12 idle entries are evicted; newest 48 survive.
        #expect(state.markdownPresentation(for: keys[0]) !== mounted[0])
        #expect(state.markdownPresentation(for: keys[59]) === mounted[59])

        let active = state.retainMarkdownPresentation(for: keys[59])
        state.reset()
        #expect(state.markdownPresentation(for: keys[59]) !== active)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1))) func assistantStreamContextKeepsStableTurnIDAcrossStreamFinish() async throws {
        let liveTurn = AssistantTurn(
            id: "local:d1:assistant", runId: "r1", workSteps: [], finalMessage: nil,
            liveState: LiveTurnState(
                runId: "r1", logicalID: "d1", phase: "streaming", text: "Hello **world**",
                activityBlocks: [], endState: nil, replaceRevision: 0
            ),
            summaryLabel: nil
        )
        let settledTurn = AssistantTurn(
            id: "local:d1:assistant", runId: "r1", workSteps: [],
            finalMessage: ChatMessage(
                role: "assistant", id: "a1", content: [.text("Hello **world**")], runId: "r1", stopReason: "stop"
            ),
            liveState: nil, summaryLabel: "Worked for 1s"
        )
        let liveContext = AssistantTurnPresentation.streamContext(for: liveTurn)
        let settledContext = AssistantTurnPresentation.streamContext(for: settledTurn)
        #expect(liveContext.turnID == "local:d1:assistant")
        #expect(settledContext.turnID == "local:d1:assistant")
        #expect(liveContext.isLive && !settledContext.isLive)

        let presentation = ChatMarkdownPresentation()
        defer { presentation.cancel() }
        let source = ChatMarkdownSource(text: "Hello **world**")
        presentation.submit(source, context: liveContext)
        try await waitUntil { !presentation.elements.isEmpty }
        let liveElements = presentation.elements

        presentation.submit(source, context: settledContext)
        #expect(presentation.resetToken == 0)
        #expect(presentation.elements == liveElements)
        try await waitUntil { presentation.displayedIsSettled }
        #expect(presentation.resetToken == 0)
        #expect(!presentation.elements.isEmpty)
    }
}
