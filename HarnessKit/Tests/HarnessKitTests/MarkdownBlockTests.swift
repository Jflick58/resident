import Foundation
import Testing

@testable import HarnessKit

struct MarkdownBlockTests {
    /// The code block among some blocks, or nil.
    private static func codeBlock(in text: String) -> (language: String, code: String, closed: Bool)? {
        MarkdownBlock.parse(text).compactMap { block in
            if case .code(let language, let code, let closed) = block {
                return (language, code, closed)
            }
            return nil
        }.first
    }

    @Test func leavesFencedBlocksAlone() {
        // What is inside a fence is code the model wrote: tidying HTML out of
        // it changed what a fenced drawing shows — a `<br>` became a line
        // break and a `<summary>` became literal stars.
        let block = Self.codeBlock(in: """
            Text before.
            ```html
            Line one<br>Line two
            <details><summary>More</summary>hidden</details>
            ```
            """)
        #expect(block?.language == "html")
        #expect(block?.code.contains("Line one<br>Line two") == true)
        #expect(block?.code.contains("<details><summary>More</summary>") == true)
        #expect(block?.code.contains("**") == false)
    }

    @Test func aCarriageReturnDoesNotHideTheLanguage() {
        // A reply written with CRLF carries the carriage return onto the fence
        // line: "svg\r" is not "svg", and the visual would render as plain code
        // instead of a card. The table and rule below ride on the same trim.
        let block = Self.codeBlock(in: "```svg\r\n<svg/>\r\n```")
        #expect(block?.language == "svg")
        #expect(block?.closed == true)
        let blocks = MarkdownBlock.parse("| a | b |\r\n|---|---|\r\n| 1 | 2 |\r\n\r\n---\r\n")
        #expect(blocks.contains { if case .table = $0 { return true }; return false })
        #expect(blocks.contains { if case .rule = $0 { return true }; return false })
    }

    @Test func tidyingDoesNotInventAFence() {
        // The br stands for a line break, but the text right after it opens a
        // fence: breaking there would make the parse read a fence the tidying
        // invented, and the code after it as a drawing.
        let blocks = MarkdownBlock.parse("hola<br>```svg\n<svg viewBox=\"0 0 2 2\"></svg>\n```")
        let languages = blocks.compactMap { block -> String? in
            if case .code(let language, _, _) = block { return language }
            return nil
        }
        #expect(!languages.contains("svg"), "\(blocks)")
    }

    @Test func aTagAtTheLineStartDoesNotInventAFence() {
        // The same trap at the line's own start: the tag comes off, and the
        // fence right after it would ride up to the start the trim leaves.
        // A word joiner stands in: it is no whitespace, so the trimmed line
        // stops before the fence and the text stays text.
        for line in ["<details>```svg", "<br>```svg", "</details>```svg", "<details open>```svg"] {
            let blocks = MarkdownBlock.parse(line + "\n<svg viewBox=\"0 0 2 2\"></svg>\n```")
            let languages = blocks.compactMap { block -> String? in
                if case .code(let language, _, _) = block { return language }
                return nil
            }
            #expect(!languages.contains("svg"), "\(line) invented a fence: \(blocks)")
        }
    }

    @Test func aLineOfManyTagsIsTidiedInOnePass() throws {
        // The parse re-runs with every batch of tokens that arrives, and the
        // tidy used to rescan the line from its start for every tag in it:
        // a line of a few thousand tags held the parse for a good fraction
        // of a second, per batch, and the batches come fast. The search moves
        // forward only now, and the line goes through in a blink.
        let breaks = String(repeating: "word<br>", count: 4_000)
        let details = String(repeating: "<details>x", count: 4_000)
        for line in [breaks, details] {
            let started = Date()
            let blocks = MarkdownBlock.parse(line)
            let elapsed = Date().timeIntervalSince(started)
            #expect(elapsed < 0.3, "Tidying the line took \(elapsed) seconds")
            #expect(!blocks.isEmpty)
        }
    }

    @Test func aNonAsciiSuffixAfterATidiedTagDoesNotTrapTheParse() {
        // Tidying replaced a tag and then kept searching from an index into
        // the string before the replacement: with a non-ASCII character right
        // after the tag the runtime trapped on the next search, and a trap
        // cannot be caught. The model's text is not trusted, so a payload can
        // arrive by prompt injection, and a saved message would crash the chat
        // on every render. The text after the tag must survive the tidy too.
        let cases: [(payload: String, survivor: String)] = [
            ("x</details>\u{200B}ALERt(123", "ALERt(123"),
            ("x<details>\u{200B}ALERt(123", "ALERt(123"),
            ("- item one\n- <details>\u{200B}nested</details>\n- item three", "item three"),
            ("a</summary>\u{200B}b<br>\u{200B}c", "b"),
        ]
        for (payload, survivor) in cases {
            let blocks = MarkdownBlock.parse(payload)
            let text = blocks.map { String(describing: $0) }.joined(separator: "\n")
            #expect(text.contains(survivor), "\(payload) lost its text: \(text)")
            #expect(!text.contains("<details"), "\(payload) kept a tag: \(text)")
            #expect(!text.contains("</details>"), "\(payload) kept a tag: \(text)")
            #expect(!text.contains("</summary>"), "\(payload) kept a tag: \(text)")
            #expect(!text.contains("<br"), "\(payload) kept a tag: \(text)")
        }
    }

    @Test func stillTidiesHtmlOutsideFences() {
        let blocks = MarkdownBlock.parse("Use <br> here\n<details><summary>More</summary>inner</details>")
        let text = blocks.map { String(describing: $0) }.joined(separator: "\n")
        #expect(!text.contains("<br>"))
        #expect(text.contains("**More**"))
    }

    @Test func aFenceIsClosedOnlyWhenItCloses() {
        #expect(Self.codeBlock(in: "```svg\n<svg viewBox=\"0 0 2 2\"></svg>\n```")?.closed == true)
        // Streaming: the fence has not arrived yet, so the block is not finished.
        #expect(Self.codeBlock(in: "```svg\n<svg view")?.closed == false)
    }

    @Test func streamingTextStillParsesAsItArrives() {
        // Half a reply must still render as what it has: a paragraph so far,
        // a code block so far.
        let blocks = MarkdownBlock.parse("Hello\n```py\nx = 1")
        guard blocks.count == 2, case .paragraph(let paragraph) = blocks.first else {
            Issue.record("Expected a paragraph and a code block, got \(blocks)")
            return
        }
        #expect(paragraph == "Hello")
    }

    @Test func readsTheBlocksTheViewRenders() {
        let blocks = MarkdownBlock.parse("""
            # Title
            - one
            - two
            > quoted
            | a | b |
            |---|---|
            | 1 | 2 |
            ---
            """)
        let kinds = blocks.map { String(describing: $0).prefix { $0 != "(" } }
        // heading, list, quote, table (both rows), rule.
        #expect(kinds.count == 5)
    }
}