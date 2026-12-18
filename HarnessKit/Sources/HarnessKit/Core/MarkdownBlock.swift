import Foundation

/// The Markdown a chat model writes, split into the blocks the app renders:
/// paragraphs, headings, lists, quotes, tables and fenced code. The app's view
/// turns each block into a SwiftUI view; parsing lives here so it is the same
/// whatever renders it.
public enum MarkdownBlock: Equatable, Sendable {
    public struct ListItem: Equatable, Sendable {
        public var marker: String
        public var text: String
        public var indent: Int

        public init(marker: String, text: String, indent: Int) {
            self.marker = marker
            self.text = text
            self.indent = indent
        }
    }

    case paragraph(String)
    case heading(Int, String)
    case list([ListItem])
    case quote(String)
    /// A fenced code block. `closed` says the fence was closed: while a reply is
    /// still streaming, the block runs to the end of what arrived and is not
    /// yet a finished block, so a preview drawn from it would be half a picture.
    case code(language: String, code: String, closed: Bool)
    case table([[String]])
    case rule

    public static func parse(_ text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var list: [ListItem] = []
        var quote: [String] = []
        var table: [[String]] = []

        func flush() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph = []
            }
            if !list.isEmpty {
                blocks.append(.list(list))
                list = []
            }
            if !quote.isEmpty {
                blocks.append(.quote(quote.joined(separator: "\n")))
                quote = []
            }
            if !table.isEmpty {
                blocks.append(.table(table))
                table = []
            }
        }

        let lines = stripSimpleHTML(text).components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            // A carriage return travels with the line when the text was
            // written with CRLF: it must not ride into the fence's language
            // ("svg\r" is not "svg") or leave a table row or rule unmatched.
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmed.hasPrefix("```") {
                flush()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                var closed = false
                index += 1
                // An unterminated fence, as during streaming, runs to the end.
                while index < lines.count {
                    if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        closed = true
                        break
                    }
                    code.append(lines[index])
                    index += 1
                }
                blocks.append(.code(language: language, code: code.joined(separator: "\n"), closed: closed))
                index += 1
                continue
            }

            if trimmed.isEmpty {
                flush()
            } else if let heading = heading(trimmed) {
                flush()
                blocks.append(heading)
            } else if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flush()
                blocks.append(.rule)
            } else if trimmed.hasPrefix("|"), trimmed.hasSuffix("|"), trimmed.count > 1 {
                if table.isEmpty { flush() }
                let cells = trimmed.dropFirst().dropLast().components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                // Skip the |---|---| separator row.
                let isSeparator = cells.allSatisfy { cell in
                    !cell.isEmpty && cell.allSatisfy { $0 == "-" || $0 == ":" }
                }
                if !isSeparator { table.append(cells) }
            } else if let item = listItem(line) {
                if list.isEmpty { flush() }
                list.append(item)
            } else if trimmed.hasPrefix(">") {
                if quote.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
            } else if !list.isEmpty {
                // A continuation line of the previous list item.
                list[list.count - 1].text += " " + trimmed
            } else {
                if !quote.isEmpty || !table.isEmpty { flush() }
                paragraph.append(trimmed)
            }
            index += 1
        }
        flush()
        return blocks
    }

    /// Models sometimes reach for HTML that Markdown renderers on the web accept.
    /// Collapsible sections are shown open, with the summary as a bold line.
    /// Fenced blocks are left alone: what is inside them is code the model wrote
    /// and the user may want to copy, and tidying it would change what a block
    /// shows — a `<br>` inside a fenced HTML drawing is markup to draw, not a
    /// line break to apply.
    static func stripSimpleHTML(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var result: [String] = []
        var insideFence = false
        for line in text.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                insideFence.toggle()
                result.append(line)
            } else {
                result.append(insideFence ? line : cleanSimpleHTML(line))
            }
        }
        return result.joined(separator: "\n")
    }

    private static func cleanSimpleHTML(_ line: String) -> String {
        var result = line
        for tag in ["<details>", "</details>", "<details open>"] {
            result = removingTagWithoutInventingAFence(tag: tag, in: result)
        }
        result = result.replacingOccurrences(of: "<summary>", with: "**")
        result = replacingFenceSafe(tag: "</summary>", in: result, with: "**")
        for tag in ["<br>", "<br/>", "<br />"] {
            result = replacingFenceSafe(tag: tag, in: result, with: "")
        }
        return result
    }

    /// Every occurrence of `tag` replaced, followed by the line break it stood
    /// for — unless the text right after it opens or closes a fence, in which
    /// case a space and a word joiner stand in: the parse reads lines, and a
    /// fence the tidying invented is one the fence tracking above never saw,
    /// the code after it would render as a drawing. The word joiner is no
    /// whitespace, so even at the line's start the trimmed line stops before
    /// the fence; the space keeps the text apart mid-line.
    ///
    /// The line is built forward in one pass: what stands in for a tag never
    /// holds the tag itself, so nothing behind the cursor is missed, and a
    /// line of many tags costs one pass, not one per tag. Building forward is
    /// also the safe order: replacing into the text as the search goes leaves
    /// every index taken before the replacement pointing into the old string,
    /// and a search started from one of them trapped — the parse renders every
    /// assistant message, and the model's text is not trusted.
    private static func replacingFenceSafe(tag: String, in text: String, with replacement: String) -> String {
        guard text.contains(tag) else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard let found = text[cursor...].range(of: tag) else {
                result += text[cursor...]
                break
            }
            let lineBreak = opensFence(text[found.upperBound...]) ? " \u{2060}" : "\n"
            result += text[cursor..<found.lowerBound]
            result += replacement
            result += lineBreak
            cursor = found.upperBound
        }
        return result
    }

    /// Every occurrence of `tag` removed, unless the removal would let the
    /// line trim into a fence: when only whitespace comes before the tag and
    /// the text after it opens one, a space and a word joiner stand in, for
    /// the reason `replacingFenceSafe` gives. `<details>` carries no line
    /// break, so unlike that one it only guards the line's own start.
    ///
    /// Built forward in one pass, for the reason `replacingFenceSafe` gives.
    /// Whether only whitespace comes before the tag is tracked as the line is
    /// built, what stands in for earlier tags included: reading it back off
    /// the built line per tag would rescan the whitespace before it. The
    /// whitespace set is the one `opensFence` trims with.
    private static func removingTagWithoutInventingAFence(tag: String, in text: String) -> String {
        guard text.contains(tag) else { return text }
        let spaces = CharacterSet.whitespaces
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        var allWhitespace = true
        while cursor < text.endIndex {
            guard let found = text[cursor...].range(of: tag) else {
                result += text[cursor...]
                break
            }
            let before = text[cursor..<found.lowerBound]
            let beforeIsWhitespace = allWhitespace && before.allSatisfy { character in
                guard let scalar = character.unicodeScalars.first else { return false }
                return spaces.contains(scalar)
            }
            let standsIn = opensFence(text[found.upperBound...]) && beforeIsWhitespace
            result += before
            if standsIn {
                result += " \u{2060}"
                allWhitespace = false
            } else {
                allWhitespace = beforeIsWhitespace
            }
            cursor = found.upperBound
        }
        return result
    }

    /// Whether the first thing that is not whitespace in `text` opens a fence.
    /// Read forward only: trimming the whole rest of the line per tag would
    /// rescan it. The whitespace set is the one the parse trims lines with:
    /// it holds the zero-width space too, and a fence behind one is a fence
    /// the trim would still see.
    private static func opensFence(_ text: Substring) -> Bool {
        let spaces = CharacterSet.whitespaces
        var cursor = text.startIndex
        while cursor != text.endIndex {
            guard let scalar = text[cursor].unicodeScalars.first, spaces.contains(scalar) else { break }
            cursor = text.index(after: cursor)
        }
        return text[cursor...].hasPrefix("```")
    }

    private static func heading(_ line: String) -> MarkdownBlock? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return .heading(hashes, String(line.dropFirst(hashes + 1)))
    }

    private static func listItem(_ line: String) -> ListItem? {
        let leading = line.prefix { $0 == " " || $0 == "\t" }
        let indent = leading.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2
        let body = line.dropFirst(leading.count)

        for bullet in ["- ", "* ", "+ "] where body.hasPrefix(bullet) {
            return ListItem(marker: "•", text: String(body.dropFirst(2)), indent: indent)
        }
        let digits = body.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3 {
            let rest = body.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                return ListItem(marker: "\(digits).", text: String(rest.dropFirst(2)), indent: indent)
            }
        }
        return nil
    }
}