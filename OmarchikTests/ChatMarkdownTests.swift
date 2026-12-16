import Foundation
import Testing

@testable import Omarchik

struct ChatMarkdownTests {
    @Test func parsesFencedCodeBlocksWithBackticksTildesIndentationAndInnerFences() {
        let sample = """
            Intro line.

              ```swift
              let x = 1
              ~~~
              inner
              ~~~
              ```

            ~~~~json
            {"ok": true}
            ~~~~
            """
        let blocks = ChatMarkdownBlock.parse(sample)
        #expect(blocks.count == 3)
        #expect(blocks[0] == .prose("Intro line."))
        #expect(blocks[1] == .code("let x = 1\n~~~\ninner\n~~~", language: "swift"))
        #expect(blocks[2] == .code("{\"ok\": true}", language: "json"))

        // Unclosed fence at EOF still produces a code block.
        let unclosed = ChatMarkdownBlock.parse("```bash\necho hi")
        #expect(unclosed == [.code("echo hi", language: "bash")])
    }

    @Test func parsesHeadingsListsBlockquotesHorizontalRulesAndParagraphs() {
        let prose = """
            # Title
            ### Section
            #NotAHeading

            - First item
              - Nested bullet
            1. Ordered one
            2) Ordered two

            > Quote line 1
            > Quote line 2

            ---
            Closing paragraph.
            """
        let elements = ChatMarkdownElement.parse(prose)
        #expect(
            elements == [
                .heading(level: 1, text: "Title"),
                .heading(level: 3, text: "Section"),
                .paragraph("#NotAHeading"),
                .listItem(ordered: false, marker: "•", indent: 0, text: "First item"),
                .listItem(ordered: false, marker: "•", indent: 1, text: "Nested bullet"),
                .listItem(ordered: true, marker: "1.", indent: 0, text: "Ordered one"),
                .listItem(ordered: true, marker: "2)", indent: 0, text: "Ordered two"),
                .blockquote("Quote line 1\nQuote line 2"),
                .horizontalRule,
                .paragraph("Closing paragraph.")
            ]
        )
    }

    @Test func inlineMarkdownPreservesWhitespaceAndParsesStylesAndLinks() {
        let styled = ChatMarkdownInline.attributed("Use **bold**, *italic*, `code`, and [docs](https://example.com)")
        #expect(String(styled.characters) == "Use bold, italic, code, and docs")
        let hasLink = styled.runs.contains { $0.link == URL(string: "https://example.com") }
        #expect(hasLink)

        // Malformed/unmatched markdown still renders cleanly without throwing.
        let plain = ChatMarkdownInline.attributed("unclosed **bold [broken(")
        #expect(String(plain.characters).contains("unclosed"))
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
}
