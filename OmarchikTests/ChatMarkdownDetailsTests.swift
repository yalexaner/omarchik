import Foundation
import Markdown
import Testing

@testable import Omarchik

struct ChatMarkdownDetailsTests {
    @Test func parsesCompactDetailsWithInnerMarkdownCodeFenceAndTrailingProse() async throws {
        let markdown = """
            <details>
            <summary>Click **here** for `info`</summary>
            Hidden **bold** text and `code`.
            ```html
            <details><summary>Literal</summary></details>
            ```
            </details>
            Trailing **prose**
            """
        let elements = await ChatMarkdownParser().parse(.init(text: markdown))
        #expect(elements.count == 2)

        guard case .details(let summary, let defaultOpen, let isClosed, let blocks) = elements[0].kind else {
            Issue.record("Expected compact details block, got \(elements)")
            return
        }
        #expect(String(summary.characters) == "Click here for info")
        #expect(summary.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        #expect(summary.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        #expect(!defaultOpen && isClosed)
        #expect(blocks.count == 2)
        if case .paragraph(let body) = blocks[0].kind {
            #expect(String(body.characters) == "Hidden bold text and code.")
            #expect(body.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        } else {
            Issue.record("Expected inner paragraph")
        }
        #expect(blocks[1].kind == .code("<details><summary>Literal</summary></details>", language: "html"))
        #expect(blocks[1].isClosedFence)

        if case .paragraph(let trailing) = elements[1].kind {
            #expect(String(trailing.characters) == "Trailing prose")
            #expect(trailing.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        } else {
            Issue.record("Expected trailing formatted paragraph")
        }
    }

    @Test func rebasesFirstLineColumnForCompactMidLineDetailsAndDualSameLineDetails() async throws {
        let singleLine = "Intro.\n\n<details><summary>Sum</summary>Hello **world**\nSecond line\n</details>"
        let elements = await ChatMarkdownParser().parse(.init(text: singleLine))
        #expect(elements.count == 2)
        guard case .details(_, _, let isClosed, let blocks) = elements[1].kind else {
            Issue.record("Expected compact details")
            return
        }
        #expect(isClosed)
        let innerStart = try #require(blocks.first?.id.start)
        // "<details><summary>Sum</summary>" is 31 bytes on line 3, so "Hello" starts at line 3, col 32.
        #expect(innerStart.line == 3 && innerStart.column == 32)

        let dual = "<details><summary>A</summary>One</details><details><summary>B</summary>Two</details>"
        let dualElements = await ChatMarkdownParser().parse(.init(text: dual))
        #expect(dualElements.count == 2)
        #expect(dualElements[0].id != dualElements[1].id)
        #expect(dualElements[0].id.start?.line == 1 && dualElements[0].id.start?.column == 1)
        #expect(dualElements[1].id.start?.line == 1 && dualElements[1].id.start?.column == 43)
        guard case .details(_, _, _, let firstBlocks) = dualElements[0].kind,
            case .details(_, _, _, let secondBlocks) = dualElements[1].kind
        else {
            Issue.record("Expected two details elements")
            return
        }
        #expect(firstBlocks.first?.id != secondBlocks.first?.id)
        #expect(firstBlocks.first?.id.start?.column == 30)
        #expect(secondBlocks.first?.id.start?.column == 72)
    }

    @Test func parsesSplitMultiBlockOpenNestedAndDefaultSummaryDetails() async throws {
        let markdown = """
            <details open>
            <summary>Outer</summary>

            Paragraph one.

            - Item 1
            - Item 2

            | Key | Value |
            | --- | --- |
            | A | 1 |

            <details>
            Inner without summary.
            </details>

            </details>
            """
        let elements = await ChatMarkdownParser().parse(.init(text: markdown))
        #expect(elements.count == 1)
        guard case .details(let summary, let defaultOpen, let isClosed, let blocks) = elements[0].kind else {
            Issue.record("Expected outer details")
            return
        }
        #expect(String(summary.characters) == "Outer")
        #expect(defaultOpen && isClosed)
        #expect(blocks.count == 4)
        guard case .paragraph = blocks[0].kind,
            case .list(let items) = blocks[1].kind,
            case .table(let table) = blocks[2].kind,
            case .details(let innerSummary, let innerOpen, let innerClosed, let innerBlocks) = blocks[3].kind
        else {
            Issue.record("Unexpected split details children: \(blocks)")
            return
        }
        #expect(items.count == 2 && table.rows.count == 1)
        #expect(String(innerSummary.characters) == "Details")
        #expect(!innerOpen && innerClosed)
        #expect(innerBlocks.first?.kind == .paragraph(AttributedString("Inner without summary.")))
    }

    @Test func parsesUnclosedDetailsAsOpenEndedWithoutDroppingBody() async throws {
        let markdown = "<details>\n<summary>Streaming</summary>\n\nFirst body paragraph.\n\nSecond body paragraph."
        let elements = await ChatMarkdownParser().parse(.init(text: markdown))
        #expect(elements.count == 1)
        guard case .details(let summary, let defaultOpen, let isClosed, let blocks) = elements[0].kind else {
            Issue.record("Expected unclosed details element")
            return
        }
        #expect(String(summary.characters) == "Streaming")
        #expect(!defaultOpen && !isClosed)
        #expect(blocks.count == 2)
        #expect(blocks[0].kind == .paragraph(AttributedString("First body paragraph.")))
        #expect(blocks[1].kind == .paragraph(AttributedString("Second body paragraph.")))
    }

    @Test func handlesInlineHTMLDetailsSummaryBreaksAndPreservesSwiftGenerics() async throws {
        let markdown = """
            Hint: <details><summary>Show</summary>42</details> and Array<String> with Result<Int, Error>.

            Line 1<br/>Line 2<br>Line 3

            | Col | Notes |
            | --- | --- |
            | A | First<br />Second |
            """
        let elements = await ChatMarkdownParser().parse(.init(text: markdown))
        #expect(elements.count == 3)

        if case .paragraph(let first) = elements[0].kind {
            #expect(String(first.characters) == "Hint: Show 42 and Array<String> with Result<Int, Error>.")
            let showRun = first.runs.first { String(first[$0.range].characters) == "Show" }
            #expect(showRun?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        } else {
            Issue.record("Expected first paragraph")
        }

        if case .paragraph(let second) = elements[1].kind {
            #expect(String(second.characters) == "Line 1\nLine 2\nLine 3")
        } else {
            Issue.record("Expected line-break paragraph")
        }

        if case .table(let table) = elements[2].kind {
            let cellText = try #require(table.rows.first?.cells.last?.text)
            #expect(String(cellText.characters) == "First\nSecond")
        } else {
            Issue.record("Expected table")
        }
    }

    @Test func incrementalSplitGuardsOpenDetailsAndMatchesIndependentAuthoritativeParser() async throws {
        let warmParser = ChatMarkdownParser()

        // 1. Streaming split <details> after a frozen intro: split freezes Intro and reparses whole <details>.
        let step1 = "Intro paragraph.\n\n<details>\n<summary>Notes</summary>\n\nFirst body."
        let step1Elements = await warmParser.parse(.init(text: step1), authoritative: false)
        let step2 = step1 + "\n\nSecond body."
        let planToStep2 = ChatMarkdownIncrementalSplit.plan(
            previousText: step1, previousElements: step1Elements, nextText: step2
        )
        #expect(planToStep2?.frozenPrefixCount == 1)
        #expect(planToStep2?.prefixLineOffset == 2)
        let step2Inc = await warmParser.parse(
            .init(text: step2), authoritative: false, previous: (.init(text: step1), step1Elements)
        )
        let step2Full = await ChatMarkdownParser().parse(.init(text: step2), authoritative: true)
        #expect(step2Inc == step2Full)

        // 2. Closing </details> and adding trailing prose: split freezes Intro on close, then freezes Intro + Details.
        let step3 = step2 + "\n\n</details>\n\nTrailing"
        let planToStep3 = ChatMarkdownIncrementalSplit.plan(
            previousText: step2, previousElements: step2Inc, nextText: step3
        )
        #expect(planToStep3?.frozenPrefixCount == 1)
        let step3Inc = await warmParser.parse(
            .init(text: step3), authoritative: false, previous: (.init(text: step2), step2Inc)
        )
        let step3Full = await ChatMarkdownParser().parse(.init(text: step3), authoritative: true)
        #expect(step3Inc == step3Full)
        #expect(step3Inc.count == 3)

        let step4 = step3 + " continued."
        let planToStep4 = ChatMarkdownIncrementalSplit.plan(
            previousText: step3, previousElements: step3Inc, nextText: step4
        )
        #expect(planToStep4?.frozenPrefixCount == 2)
        #expect(planToStep4?.prefixLineOffset == 11)
        let step4Inc = await warmParser.parse(
            .init(text: step4), authoritative: false, previous: (.init(text: step3), step3Inc)
        )
        let step4Full = await ChatMarkdownParser().parse(.init(text: step4), authoritative: true)
        #expect(step4Inc == step4Full)

        // 3. Compact mid-line <details> inside incremental tail matches independent authoritative parser exactly.
        let compactBase = "Intro paragraph.\n\n<details><summary>Sum</summary>First line\nSecond"
        let compactPrev = await warmParser.parse(.init(text: compactBase), authoritative: false)
        let compactNext = compactBase + " line\n</details>\n\nAfter."
        let compactPlan = ChatMarkdownIncrementalSplit.plan(
            previousText: compactBase, previousElements: compactPrev, nextText: compactNext
        )
        #expect(compactPlan?.frozenPrefixCount == 1 && compactPlan?.prefixLineOffset == 2)
        let compactInc = await warmParser.parse(
            .init(text: compactNext), authoritative: false, previous: (.init(text: compactBase), compactPrev)
        )
        let compactFull = await ChatMarkdownParser().parse(.init(text: compactNext), authoritative: true)
        #expect(compactInc == compactFull)
    }

    @Test func incrementalSplitRejectsOpenDetailsPrefixClosingDetailsTailAndSameLineDualDetails() async throws {
        // Synthetic boundary where an unclosed <details> sits before the split line must NOT split.
        let openPrefixLines: [Substring] = ["<details>", "<summary>S</summary>", "", "Body", ""]
        #expect(ChatMarkdownDetailsParser.hasOpenDetails(in: openPrefixLines))
        let fencedLines: [Substring] = ["```html", "<details>", "```", ""]
        #expect(!ChatMarkdownDetailsParser.hasOpenDetails(in: fencedLines))

        // Tail starting with </details> must be rejected by isSafeTailStart.
        let tailClosingPrev = "Intro.\n\nParagraph.\n\n</details>"
        let prevEls = [
            ChatMarkdownElement(
                id: .init(start: SourceLocation(line: 1, column: 1, source: nil), fallback: nil),
                kind: .paragraph(AttributedString("Intro."))
            ),
            ChatMarkdownElement(
                id: .init(start: SourceLocation(line: 5, column: 1, source: nil), fallback: nil),
                kind: .paragraph(AttributedString("</details>"))
            )
        ]
        #expect(
            ChatMarkdownIncrementalSplit.plan(
                previousText: tailClosingPrev, previousElements: prevEls, nextText: tailClosingPrev + "\n"
            ) == nil
        )

        // Two compact <details> on the same line after a blank line must not split and duplicate the first.
        let dualBase = "Intro.\n\n<details><summary>A</summary>1</details><details><summary>B</summary>2</details>"
        let dualPrev = await ChatMarkdownParser().parse(.init(text: dualBase), authoritative: false)
        let dualNext = dualBase + "\n\nTail."
        #expect(
            ChatMarkdownIncrementalSplit.plan(
                previousText: dualBase, previousElements: dualPrev, nextText: dualNext
            ) == nil
        )
        let dualInc = await ChatMarkdownParser().parse(
            .init(text: dualNext), authoritative: false, previous: (.init(text: dualBase), dualPrev)
        )
        let dualFull = await ChatMarkdownParser().parse(.init(text: dualNext), authoritative: true)
        #expect(dualInc == dualFull && dualInc.count == 4)
    }

    @Test func detailsKeyDisambiguatesSlotsAndNilSourceRanges() {
        let sameCoord = ChatMarkdownElement.ElementID(
            start: SourceLocation(line: 1, column: 1, source: nil), fallback: nil
        )
        let slotA = ChatMarkdownDetailsKey.make(
            presentationKey: "r1\u{1F}prose-0", elementID: sameCoord, ancestryPath: "", siblingIndex: 0
        )
        let slotB = ChatMarkdownDetailsKey.make(
            presentationKey: "r1\u{1F}prose-1", elementID: sameCoord, ancestryPath: "", siblingIndex: 0
        )
        #expect(slotA != slotB)

        let nilRange = ChatMarkdownElement.ElementID(start: nil, fallback: 0)
        let listItem0 = ChatMarkdownDetailsKey.make(
            presentationKey: "r1\u{1F}prose-0", elementID: nilRange, ancestryPath: "0.0", siblingIndex: 0
        )
        let listItem1 = ChatMarkdownDetailsKey.make(
            presentationKey: "r1\u{1F}prose-0", elementID: nilRange, ancestryPath: "0.1", siblingIndex: 0
        )
        #expect(listItem0 != listItem1)
    }

    @Test func horizontalOverflowGeometryGuardsBounceThresholdAndInsets() {
        // Short fit and leading rubber-band bounce never show overflow cue.
        #expect(
            !HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 220, trailingInset: 0, containerWidth: 320, offsetX: 0
            ))
        #expect(
            !HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 220, trailingInset: 0, containerWidth: 320, offsetX: -24
            ))
        #expect(
            !HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 322, trailingInset: 0, containerWidth: 320, offsetX: 0
            ))
        #expect(
            !HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 500, trailingInset: 0, containerWidth: 0, offsetX: 0
            ))

        // Wide content shows cue at rest, on leading bounce, and mid-scroll, then hides within 2 pt of trailing end.
        #expect(
            HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 500, trailingInset: 0, containerWidth: 320, offsetX: 0
            ))
        #expect(
            HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 500, trailingInset: 0, containerWidth: 320, offsetX: -18
            ))
        #expect(
            HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 500, trailingInset: 0, containerWidth: 320, offsetX: 120
            ))
        #expect(
            !HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 500, trailingInset: 0, containerWidth: 320, offsetX: 178
            ))
        #expect(
            !HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 500, trailingInset: 0, containerWidth: 320, offsetX: 205
            ))

        // Trailing inset extends scrollable range accurately.
        #expect(
            HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 320, trailingInset: 10, containerWidth: 320, offsetX: 0
            ))
        #expect(
            !HorizontalOverflowGeometry.canScrollTrailing(
                contentWidth: 320, trailingInset: 10, containerWidth: 320, offsetX: 8
            ))
    }

    @Test func inlineClosingDetailsTagClosesFramePreservesSidesMatchesIncrementalAndIgnoresCodeSpan() async throws {
        // 1. Mid-paragraph </details> closes the open frame so trailing paragraphs stay top-level.
        let source = "<details><summary>Notes</summary>\n\nBody</details>\n\nFinal answer"
        let elements = await ChatMarkdownParser().parse(.init(text: source))
        #expect(elements.count == 2)
        guard case .details(let summary, _, let isClosed, let blocks) = elements.first?.kind else {
            Issue.record("Expected closed details element, got \(elements)")
            return
        }
        #expect(String(summary.characters) == "Notes" && isClosed)
        #expect(blocks.count == 1 && blocks.first?.kind == .paragraph(AttributedString("Body")))
        #expect(elements.last?.kind == .paragraph(AttributedString("Final answer")))

        // 2. Text on both sides of an inline </details> preserves inline styles on both sides.
        let bothSides = "<details><summary>Notes</summary>\n\nBody **bold**</details> *After*"
        let bothEls = await ChatMarkdownParser().parse(.init(text: bothSides))
        #expect(bothEls.count == 2)
        guard case .details(_, _, let bothClosed, let bothBlocks) = bothEls.first?.kind,
            case .paragraph(let inner) = bothBlocks.first?.kind,
            case .paragraph(let after) = bothEls.last?.kind
        else {
            Issue.record("Expected closed details + trailing paragraph, got \(bothEls)")
            return
        }
        #expect(bothClosed && String(inner.characters) == "Body bold" && String(after.characters) == "After")

        // 3. Uncached incremental parse matches authoritative full parse across streaming progression.
        let warm = ChatMarkdownParser()
        let step1 = "Intro.\n\n<details><summary>Notes</summary>\n\nBody"
        let els1 = await warm.parse(.init(text: step1), authoritative: false)
        let step2 = step1 + "</details>\n\nFinal"
        let plan2 = ChatMarkdownIncrementalSplit.plan(previousText: step1, previousElements: els1, nextText: step2)
        #expect(plan2?.frozenPrefixCount == 1)
        let els2Inc = await warm.parse(.init(text: step2), authoritative: false, previous: (.init(text: step1), els1))
        let els2Full = await ChatMarkdownParser().parse(.init(text: step2), authoritative: true)
        #expect(els2Inc == els2Full && els2Inc.count == 3)

        let step3 = step2 + " answer"
        let plan3 = ChatMarkdownIncrementalSplit.plan(previousText: step2, previousElements: els2Inc, nextText: step3)
        #expect(plan3?.frozenPrefixCount == 2)
        let els3Inc = await warm.parse(
            .init(text: step3), authoritative: false, previous: (.init(text: step2), els2Inc)
        )
        let els3Full = await ChatMarkdownParser().parse(.init(text: step3), authoritative: true)
        #expect(els3Inc == els3Full)

        // 4. Control: inline code `</details>` must NOT close the disclosure.
        let codeControl = "<details><summary>Notes</summary>\n\nBody `</details>` still inside"
        let codeEls = await ChatMarkdownParser().parse(.init(text: codeControl))
        #expect(codeEls.count == 1)
        if case .details(_, _, let codeClosed, _) = codeEls.first?.kind {
            #expect(!codeClosed)
        } else {
            Issue.record("Expected unclosed details when </details> is inside inline code")
        }
    }
}
