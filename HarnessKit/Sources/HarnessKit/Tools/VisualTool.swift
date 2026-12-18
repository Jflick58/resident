import Foundation

/// A visual the model drew — an SVG image or an HTML fragment — made safe to
/// show in the chat.
///
/// The markup is checked and cleaned when the artifact is made, so the app can
/// render whatever it is handed without checking again: no scripts, no event
/// handlers, no links that leave the page. What a model writes is untrusted
/// text, and a small model writes it worse than a careful one.
public struct VisualArtifact: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case svg
        case html

        /// How to name this kind when telling the model what happened.
        var article: String { self == .svg ? "an SVG image" : "an HTML visual" }
    }

    public var id: UUID
    public var kind: Kind
    /// A short name for the visual, never empty.
    public var title: String
    /// The cleaned markup, safe to render as it is.
    public var markup: String

    public init(id: UUID = UUID(), kind: Kind, title: String, markup: String) {
        self.id = id
        self.kind = kind
        self.title = title
        self.markup = markup
    }

    /// Why markup cannot be shown. The message is written for the model, so it
    /// can fix its call and try again.
    public enum Failure: Error, CustomStringConvertible {
        case empty
        /// Over this, a visual is a wall of markup rather than a picture.
        case tooLong(Int)
        case notAnSVG
        case notMarkup

        public var description: String {
            switch self {
            case .empty:
                return """
                    No markup arrived: `content` is missing or empty, which is how a call cut off \
                    by the reply's token limit looks. Draw a smaller, simpler visual and send \
                    the whole markup.
                    """
            case .tooLong(let count): return "That is \(count) characters of markup, over the \(VisualArtifact.maximumCharacters) allowed."
            case .notAnSVG: return "The content is not an SVG: it has no <svg ...> element."
            case .notMarkup: return "The content is not markup: it has no tags such as <div> or <circle>."
            }
        }
    }

    /// Longest markup accepted, counted before cleaning.
    public static let maximumCharacters = 60_000

    /// Longest title kept: it rides in the cache key, the card's header and
    /// the result the model reads back, and a reply can write one as long as
    /// a book.
    public static let maximumTitleCharacters = 120

    /// Cleaned artifacts by what went in. The chat re-renders a message with
    /// every batch of tokens that arrives, and re-cleaning the same markup on
    /// the main thread each time is the warmest path there is: the answer is
    /// kept here instead, bounded by total cost.
    private static let cleaned: NSCache<NSString, KeptArtifact> = {
        let cache = NSCache<NSString, KeptArtifact>()
        cache.totalCostLimit = 8 * 1_024 * 1_024
        return cache
    }()

    /// The box the cache holds: it keeps classes, the artifact is a value.
    private final class KeptArtifact {
        let artifact: VisualArtifact
        init(_ artifact: VisualArtifact) { self.artifact = artifact }
    }

    /// Makes an artifact from what the model wrote. Throws `Failure` when the
    /// content cannot be shown.
    public init(kind: Kind, title: String, content: String) throws {
        // The title is bounded the way the content is: it is kept, keyed and
        // shown in the card's header and the result the model reads, and a
        // reply can write one as long as a book. Trimmed before the cut so
        // the cut falls after the whitespace, not before the words.
        let title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maximumTitleCharacters))
        // The title's length prefixes it so the key is one-to-one with the
        // input: a title holding the separator could otherwise land on the
        // key of another input, and the cache would hand back the wrong
        // artifact. kind carries no separator, and the length pins where the
        // title ends however many separators it holds.
        let key = "\(kind)|\(title.utf16.count)|\(title)|\(content)" as NSString
        if let kept = Self.cleaned.object(forKey: key) {
            self = kept.artifact
            return
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.empty }
        guard trimmed.count <= Self.maximumCharacters else { throw Failure.tooLong(trimmed.count) }
        let cleaned = Self.sanitize(Self.unfence(trimmed), kind: kind)
        switch kind {
        case .svg:
            guard cleaned.range(of: "<svg", options: .caseInsensitive) != nil else { throw Failure.notAnSVG }
        case .html:
            guard cleaned.range(of: #"<[a-zA-Z]"#, options: .regularExpression) != nil else { throw Failure.notMarkup }
        }
        let artifact = Self.init(
            kind: kind, title: title.isEmpty ? (kind == .svg ? "Image" : "Visual") : title, markup: cleaned)
        // The cost counts what the cache holds: the key (kind, title and the
        // content) and the cleaned markup the artifact keeps, so the bound is
        // closer to the memory used than the content alone was.
        Self.cleaned.setObject(KeptArtifact(artifact), forKey: key, cost: key.length + content.utf16.count)
        self = artifact
    }

    /// Makes an artifact from a `show_visual` call's arguments, working out the
    /// kind from the content when it is missing or unclear.
    public static func artifact(from arguments: JSONValue) throws -> VisualArtifact {
        let content = arguments["content"]?.stringValue ?? ""
        let named = (arguments["kind"]?.stringValue ?? "").lowercased()
        let kind: Kind
        switch named {
        case "svg", "image": kind = .svg
        case "html", "page", "web": kind = .html
        // Anything else — "plan", "chart", a typo — is no format: the content says.
        default: kind = content.lowercased().contains("<svg") ? .svg : .html
        }
        return try VisualArtifact(kind: kind, title: arguments["title"]?.stringValue ?? "", content: content)
    }

    /// Removes markdown code fences around markup. Small models wrap what they
    /// write in ```svg or ```xml often enough that unwrapping it here keeps the
    /// chat's own preview from showing the raw source. The patterns are read
    /// with the regex engine itself: a reply can end its lines with the `\r\n`
    /// pair, and the String's own reading takes that pair as one piece it
    /// cannot split between the whitespace run and the newline, so it would
    /// miss the opening fence entirely and the language tag would ride on top
    /// of the drawing.
    static func unfence(_ text: String) -> String {
        var result = text
        if let opening = firstMatch(of: #"^\s*```[a-zA-Z]*\s*\n"#, in: result) {
            result = String(result[opening.upperBound...])
        }
        // The closing fence is looked for directly, not by pattern: the
        // pattern's `\s*` before the ``` backtracks over every character of a
        // long run of whitespace when no fence is there to close it, and a
        // reply can be a wall of those. The last ``` is found and it closes
        // only when nothing but whitespace follows it; the run before it is
        // trimmed away below either way, so leaving it out of the cut changes
        // nothing.
        if let fence = result.range(of: "```", options: .backwards),
            result[fence.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            result = String(result[..<fence.lowerBound])
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cleans markup so it can be shown: no code runs, no handler fires, and
    /// nothing loads from or navigates to another page. This is the first layer:
    /// the page it is shown in (`VisualPage`) fences whatever got through with a
    /// Content-Security-Policy that runs no script but its own and loads nothing
    /// from anywhere, and the view cancels every navigation past the first load.
    static func sanitize(_ markup: String, kind: Kind) -> String {
        var text = markup
        // Elements the parser reads as raw text until their closing tag: an
        // unclosed one swallows everything after it, the page's own measuring
        // script included. They go first: what they hid is markup once they
        // are gone, for the passes below to take care of.
        for tag in ["textarea", "title", "style", "xmp", "template", "noscript", "noembed", "noframes"] {
            text = removeUnclosedRawTextTags(of: tag, from: text)
        }
        // plaintext never closes: everything after its tag is text by definition.
        text = removeStartTags(of: "plaintext", from: text)
        // Elements that run code or load whole pages of their own.
        for tag in ["script", "iframe", "object", "embed", "frame", "frameset", "applet"] {
            text = removePaired(tag, from: text)
            text = removeStartTags(of: tag, from: text)
        }
        // Every meta element goes, quoted or not: a meta refresh sends the page
        // elsewhere with no spelling a regex can list, and a visual needs no
        // other meta element.
        text = removeStartTags(of: "meta", from: text)
        // SVG: a foreignObject carries arbitrary HTML into the image.
        if kind == .svg { text = removePaired("foreignObject", from: text) }
        // Event handler attributes: onclick, onload, onerror, ... Removed inside
        // start tags only, so an equals sign in ordinary text or in an SVG label
        // is left alone.
        text = removeHandlers(in: text)
        // URLs that run code or fetch a page of their own. The value is decoded
        // before it is judged, so an entity, a capital letter or a stray tab in
        // the scheme (`&#74;avascript:`, `java&#9;script:`) is the same scheme.
        text = neutralizeDangerousURLs(in: text)
        // An SVG with a fixed size but no viewBox would be cropped, not scaled,
        // when the card shrinks it.
        if kind == .svg { text = addViewBoxIfNeeded(in: text) }
        // A start tag with no `>` to close it runs to the end of the text. The
        // parser drops it and everything after, and in the page it would fuse
        // with the wrapper's measuring script and hand that script's nonce to
        // whatever the tag pointed at. It goes, and the rest with it.
        text = removeUnclosedTags(from: text)
        return text
    }

    /// Removes a paired element — `<tag …> … </tag>` and everything between —
    /// scanned directly instead of by pattern: the pattern's `[^>]*` rescans
    /// the rest of the text from every opening it meets when no `>` follows,
    /// and a reply can be a wall of those.
    static func removePaired(_ tag: String, from html: String) -> String {
        // Without a closing tag anywhere the scan has nothing to pair with,
        // and it walks the whole text from every opening it finds: skip it.
        guard html.range(of: "</\(tag)", options: .caseInsensitive) != nil else { return html }
        var result = ""
        var rest = Substring(html)
        while let open = rest.firstIndex(of: "<") {
            result += rest[..<open]
            rest = rest[open...]
            guard tagNameEnd(of: tag, in: rest) != nil else {
                result += "<"
                rest = rest.dropFirst()
                continue
            }
            // The opening tag ends at the first `>`, the way `[^>]*>` reads
            // it. A tag that never closes runs to the end of the text, and
            // nothing after it — no other opening, no closer — can complete
            // a pair either: the scan ends here.
            guard let tagEnd = rest.firstIndex(of: ">") else {
                result += String(rest)
                return result
            }
            // The pair ends at the first closing tag after the opening. With
            // no closing tag after this one, no later opening has one either:
            // the scan ends here too.
            guard let pairEnd = endOfPairedTag(tag, in: rest, from: tagEnd) else {
                result += String(rest)
                return result
            }
            result += " "
            rest = rest[pairEnd...]
        }
        result += String(rest)
        return result
    }

    /// Removes the start tags of `tag` — `<tag …>` or `<tag …/>`, in any case,
    /// quoted or not — and nothing else, scanned directly for the same reason
    /// `removePaired` is: a pattern's `[^>]*` rescans everything after it from
    /// every `<tag` when no `>` follows.
    static func removeStartTags(of tag: String, from text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "<") {
            result += rest[..<open]
            rest = rest[open...]
            guard tagNameEnd(of: tag, in: rest) != nil else {
                result += "<"
                rest = rest.dropFirst()
                continue
            }
            // The tag ends at the first `>`. An unclosed one runs to the end
            // of the text: no later `<tag` can close either, and the scan
            // ends here.
            guard let tagEnd = rest.firstIndex(of: ">") else {
                result += String(rest)
                return result
            }
            result += " "
            rest = rest[rest.index(after: tagEnd)...]
        }
        result += String(rest)
        return result
    }

    /// Removes the openings of a raw text element that has no closing tag
    /// after it. The parser reads everything between an opening and its
    /// closing tag as text, so an unclosed opening swallows the rest of the
    /// page — the wrapper's measuring script included — and the opening goes:
    /// its content stays, it was written, and only the tag that swallows
    /// does not.
    ///
    /// An opening paired with a closing tag is left: the parser pairs them
    /// and swallows nothing. So is everything inside a pair: the parser
    /// reads it as text, tags and all.
    static func removeUnclosedRawTextTags(of tag: String, from text: String) -> String {
        // Without a closing tag anywhere, every opening is unclosed: they
        // all go in one pass.
        guard text.range(of: "</\(tag)", options: .caseInsensitive) != nil else {
            return removeStartTags(of: tag, from: text)
        }
        var result = ""
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "<") {
            result += rest[..<open]
            rest = rest[open...]
            guard tagNameEnd(of: tag, in: rest) != nil else {
                result += "<"
                rest = rest.dropFirst()
                continue
            }
            guard let tagEnd = rest.firstIndex(of: ">") else {
                result += String(rest)
                return result
            }
            guard let pairEnd = endOfPairedTag(tag, in: rest, from: tagEnd) else {
                // No closing tag after this opening: it swallows everything
                // after, and so would every later opening, none of which can
                // close either. This one goes, and so does every one after;
                // the text between stays.
                result += removeStartTags(of: tag, from: String(rest[rest.index(after: tagEnd)...]))
                return result
            }
            // Paired: keep the whole pair, and look on past its closing tag.
            result += String(rest[..<pairEnd])
            rest = rest[pairEnd...]
        }
        result += String(rest)
        return result
    }

    /// The index just past the tag name when the tag at the start of `rest` —
    /// a `<` and a name — is `tag`, the way `<tag\b` reads the pattern: the
    /// name's letters, in any case, and the character after them not attached
    /// to a longer name. `<scriptx` and `<script5` are not `<script`;
    /// `<script/`, `<script ` and `<script>` are.
    static func tagNameEnd(of tag: String, in rest: Substring) -> String.Index? {
        nameEndIfStandalone(of: tag, in: rest, from: rest.index(after: rest.startIndex))
    }

    /// The index just past the run of name letters starting at `from` when
    /// that run is `tag` in any case and stands on its own: a letter, digit
    /// or underscore right after it continues a longer name, and `<scriptx`
    /// is not `<script`, the word boundary of the pattern.
    static func nameEndIfStandalone(of tag: String, in text: Substring, from start: String.Index) -> String.Index? {
        var cursor = start
        while cursor != text.endIndex {
            let character = text[cursor]
            guard character.isASCII, character.isLetter else { break }
            cursor = text.index(after: cursor)
        }
        let name = text[start..<cursor]
        guard name.count == tag.count, name.lowercased() == tag.lowercased() else { return nil }
        if cursor != text.endIndex {
            let next = text[cursor]
            if next.isLetter || next.isNumber || next == "_" { return nil }
        }
        return cursor
    }

    /// The whitespace HTML allows between a closing tag's name and its
    /// bracket: tab, LF, FF, CR, space. Wider sets (NBSP, the line and
    /// paragraph separators) do not close a tag in the browser: the name
    /// grows the character instead.
    static let closingTagSpaces = CharacterSet(charactersIn: " \t\n\r\u{000C}")

    /// The index just past the first closing tag of `tag` at or after `from`:
    /// `</tag`, in any case, then only the whitespace HTML allows, then `>`.
    /// Nil when no closing tag follows.
    static func endOfPairedTag(_ tag: String, in text: Substring, from start: String.Index) -> String.Index? {
        var rest = text[start...]
        while let open = rest.firstIndex(of: "<") {
            rest = rest[open...]
            // A closing bracket with the name right after it: the pattern
            // spells the tag out, so `</ script>` is not a closing tag.
            let afterBracket = rest.index(after: rest.startIndex)
            guard afterBracket != rest.endIndex, rest[afterBracket] == "/",
                let nameEnd = nameEndIfStandalone(of: tag, in: rest, from: rest.index(after: afterBracket)) else {
                rest = rest.dropFirst()
                continue
            }
            // Only the whitespace HTML allows between the name and the
            // closing bracket: tab, LF, FF, CR or space. `isWhitespace` is
            // wider (NBSP, the line and paragraph separators), and a closing
            // tag written with one of those does not close in the browser:
            // the name grows the character, the element stays open, and it
            // swallows the rest of the page.
            var cursor = nameEnd
            while cursor != rest.endIndex,
                let scalar = rest[cursor].unicodeScalars.first, closingTagSpaces.contains(scalar) {
                cursor = rest.index(after: cursor)
            }
            guard cursor != rest.endIndex, rest[cursor] == ">" else {
                rest = rest.dropFirst()
                continue
            }
            return rest.index(after: cursor)
        }
        return nil
    }

    static func replace(_ pattern: String, in text: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
    }

    /// The range of the first match of `pattern` in `text`, read with the
    /// regex engine itself: the String's own regex reading takes a `\r\n`
    /// line ending as one piece it cannot match inside, and a pattern that
    /// splits that piece — a whitespace run before the newline, say — finds
    /// no match there at all.
    static func firstMatch(of pattern: String, in text: String) -> Range<String.Index>? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return Range(match.range, in: text)
    }

    /// The handlers among a tag's attributes, in any spelling: separated by a
    /// space (`onclick=`), by a slash (`<svg/onload=`) or by nothing at all
    /// (`src="x"onerror=`). A space or a slash is consumed with the handler,
    /// but a quote is only looked for, never taken: it is the value before the
    /// handler closing, and dropping it would leave that value unterminated.
    /// The value is quoted, and an unquoted value stops before the characters
    /// that could belong to the tag rather than to the value.
    static let handlerPattern = #"(?i)(?:^|[\s/]|(?<=["']))on[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'<>=]+)"#

    /// Removes event handler attributes from the start tags in `markup`. Only
    /// start tags are touched: `Set once = 3` in a paragraph, or `one = 1` in an
    /// SVG label, is text and stays.
    /// The replacement is a space, and a space can glue what a match leaves
    /// behind onto what follows it: `onerror/onerror=z=JS` came out as
    /// `onerror =JS`, which an HTML parser reads as the real handler
    /// `onerror="JS"` on an element that fires. The glued form matches
    /// again, so the pass runs until the output is stable. Every pass that
    /// finds a match shortens the text (a match runs at least six characters
    /// and its replacement is one), so the loop ends.
    static func removeHandlers(in markup: String) -> String {
        var result = markup
        while true {
            let cleaned = removingHandlersOnce(in: result)
            if cleaned == result { return result }
            result = cleaned
        }
    }

    private static func removingHandlersOnce(in markup: String) -> String {
        var result = ""
        var rest = Substring(markup)
        while let open = rest.firstIndex(of: "<") {
            result += rest[..<open]
            rest = rest[open...]
            // A start tag: a letter right after the bracket.
            guard let name = rest.dropFirst().first, name.isASCII, name.isLetter else {
                result += "<"
                rest = rest.dropFirst()
                continue
            }
            guard let end = endOfStartTag(in: rest) else {
                // An unclosed tag: nothing after it opens another one.
                result += String(rest)
                return result
            }
            // Everything between the tag name and the closing `>` is attribute
            // country: handlers go, the rest of the tag is kept as it is.
            var head = String(rest[rest.index(after: rest.startIndex)...end])
            if let close = head.lastIndex(of: ">") {
                let attributes = head[..<close]
                let cleaned = replace(handlerPattern, in: String(attributes), with: " ")
                head.replaceSubrange(attributes.startIndex..<close, with: cleaned)
            }
            result += "<" + head
            rest = rest[rest.index(after: end)...]
        }
        result += String(rest)
        return result
    }

    /// The index of the `>` that closes the start tag at the start of `rest`:
    /// the first bracket outside a quoted attribute value, because a parser
    /// holds a value open past a bracket inside it, so `src="a>b" onerror=…`
    /// is one tag with a handler, not two. Nil when no such bracket follows
    /// and the tag runs to the end of the text.
    static func endOfStartTag(in rest: Substring) -> String.Index? {
        var inValue: Character?
        var valueMayOpen = false
        var cursor = rest.index(after: rest.startIndex)
        while cursor != rest.endIndex {
            let character = rest[cursor]
            if let holder = inValue {
                if character == holder { inValue = nil }
            } else {
                if character == "\"" || character == "'" {
                    if valueMayOpen { inValue = character }
                    valueMayOpen = false
                } else if character == "=" {
                    valueMayOpen = true
                } else if !character.isWhitespace {
                    valueMayOpen = false
                }
                if character == ">" {
                    return cursor
                }
            }
            cursor = rest.index(after: cursor)
        }
        return nil
    }

    /// Drops an unterminated start tag — a `<` and a name with no `>` to close
    /// it — and everything after it. The parser throws an unterminated tag
    /// away at the end of the text, so nothing after it survives either. Left
    /// in the page it is worse than useless: an unclosed `<script src=…`
    /// swallows the wrapper's own `<script nonce=…>` as its attributes and
    /// hands the wrapper's nonce to whatever the tag points at. Taking the
    /// tag and the rest with it makes that fusion impossible.
    static func removeUnclosedTags(from text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "<") {
            result += rest[..<open]
            rest = rest[open...]
            // A start tag: a letter right after the bracket.
            guard let name = rest.dropFirst().first, name.isASCII, name.isLetter else {
                result += "<"
                rest = rest.dropFirst()
                continue
            }
            // The tag ends at the first bracket outside a quoted attribute
            // value. No such bracket means the tag runs to the end of the
            // text: it and everything after it are thrown away.
            guard let end = endOfStartTag(in: rest) else {
                return result
            }
            result += String(rest[...end])
            rest = rest[rest.index(after: end)...]
        }
        result += String(rest)
        return result
    }

    /// A URL attribute whose value can run code or fetch a page: href, src,
    /// xlink:href, action, formaction. The value is quoted, unquoted, or empty.
    static let urlPattern = #"(?i)\b(href|xlink:href|src|action|formaction)(\s*=\s*)("[^"]*"|'[^']*'|[^\s"'<>=]+)"#

    /// Rewrites values whose scheme runs code or is a page of its own
    /// (`javascript:`, `vbscript:`, `livescript:`, `data:text/html`) to
    /// `about:blank`, in whatever spelling they arrived in.
    static func neutralizeDangerousURLs(in markup: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: urlPattern) else { return markup }
        var result = markup
        var searchFrom = 0
        while searchFrom <= (result as NSString).length {
            let scope = NSRange(location: searchFrom, length: (result as NSString).length - searchFrom)
            guard searchFrom < (result as NSString).length,
                let match = regex.firstMatch(in: result, range: scope)
            else { break }
            let valueRange = match.range(at: 3)
            let value = (result as NSString).substring(with: valueRange)
            let bare = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if isDangerousScheme(decodedURL(bare)) {
                let replacement = value.hasPrefix("\"") || value.hasPrefix("'")
                    ? "\(value.first!)about:blank\(value.first!)" : "about:blank"
                result = (result as NSString).replacingCharacters(
                    in: valueRange, with: replacement)
                searchFrom = valueRange.location + (replacement as NSString).length
            } else {
                searchFrom = match.range.location + match.range.length
            }
        }
        return result
    }

    /// The value of a URL attribute as a browser would read it: entities decoded
    /// (`&#74;`, `&#x6A;`, `&#X6A;`, `&colon;`, `&Tab;`, with or without the
    /// closing semicolon), whitespace and control characters dropped, case folded.
    static func decodedURL(_ value: String) -> String {
        var text = decodingNamedEntities(in: value)
        // Numeric entities, decimal and hexadecimal, the closing semicolon
        // included or not: the parser decodes both and reports the missing one.
        // The x of a hexadecimal entity is a letter like any other, written
        // either way: `&#X6A;` names the same character as `&#x6A;`.
        for (pattern, radix) in [("&#0*(\\d+);?", 10), ("&#[xX]0*([0-9a-fA-F]+);?", 16)] {
            text = decodingNumericEntities(in: text, pattern: pattern, radix: radix)
        }
        // Whitespace and control characters anywhere in the value are noise a
        // browser skips inside a scheme.
        let kept = text.unicodeScalars.filter { !$0.properties.isWhitespace && $0.value >= 0x20 && $0 != "\u{7F}" }
        return String(kept).lowercased()
    }

    /// `text` with the named entities the standard defines replaced by their
    /// characters, in whichever case they were written: the parser decodes
    /// `&Tab;` and `&tab;` alike, and a scheme with a tab inside it is the
    /// scheme with the tab removed.
    private static func decodingNamedEntities(in text: String) -> String {
        var result = text
        for (name, character) in [("colon", ":"), ("tab", "\t"), ("newline", "\n")] {
            guard let regex = try? NSRegularExpression(pattern: "(?i)&\(name);") else { continue }
            result = regex.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result), withTemplate: NSRegularExpression.escapedTemplate(for: character))
        }
        return result
    }

    /// `text` with the numeric entities matching `pattern` replaced by the
    /// characters they name. The replacements go in back to front, in UTF-16
    /// coordinates, so each lands where its match was found: converting a
    /// position found in one string to an index in another that has already
    /// changed length lands somewhere else, or past its end.
    private static func decodingNumericEntities(in text: String, pattern: String, radix: Int) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        var matches: [NSTextCheckingResult] = []
        regex.enumerateMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) { match, _, _ in
            if let match { matches.append(match) }
        }
        var result = text
        for match in matches.reversed() {
            guard let whole = Range(match.range, in: result),
                let digits = Range(match.range(at: 1), in: result),
                let code = UInt32(result[digits], radix: radix),
                let scalar = Unicode.Scalar(code)
            else { continue }
            result.replaceSubrange(whole, with: String(Character(scalar)))
        }
        return result
    }

    /// Whether a decoded URL value is a scheme that runs code or is a page of
    /// its own. Other `data:` values (an image, a font) are not: the page's
    /// policy allows `data:` images and nothing further.
    static func isDangerousScheme(_ decoded: String) -> Bool {
        for scheme in ["javascript:", "vbscript:", "livescript:"] where decoded.hasPrefix(scheme) { return true }
        if decoded.hasPrefix("data:") {
            let rest = decoded.dropFirst("data:".count)
            return rest.hasPrefix("text/html") || rest.hasPrefix("application/xhtml")
        }
        return false
    }

    /// Gives an SVG that states its own pixel size but carries no `viewBox` the
    /// viewBox those numbers describe, so `max-width: 100%` scales the whole
    /// drawing into the card instead of showing its top-left corner.
    static func addViewBoxIfNeeded(in markup: String) -> String {
        guard let (tagStart, tagEnd) = firstStartTag(of: "svg", in: markup) else { return markup }
        let tag = String(markup[tagStart..<tagEnd])
        guard tag.range(of: "viewbox", options: .caseInsensitive) == nil else { return markup }
        guard let width = lengthAttribute("width", in: tag), let height = lengthAttribute("height", in: tag),
            width > 0, height > 0
        else { return markup }
        let inserted = " viewBox=\"0 0 \(Self.number(width)) \(Self.number(height))\""
        var result = markup
        result.replaceSubrange(tagStart..<tagEnd, with: "<svg" + inserted + String(tag.dropFirst(4)))
        return result
    }

    /// The range of the first start tag of `tag`, its `<` and `>` included —
    /// scanned directly for the reason `removeStartTags` is: a pattern's
    /// `[^>]*` rescans the rest of the text from every `<svg` when no `>`
    /// follows. Nil when there is no complete start tag.
    static func firstStartTag(of tag: String, in text: String) -> (start: String.Index, end: String.Index)? {
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "<") {
            let candidate = rest[open...]
            guard tagNameEnd(of: tag, in: candidate) != nil else {
                rest = rest[rest.index(after: open)...]
                continue
            }
            guard let close = candidate.firstIndex(of: ">") else { return nil }
            return (open, rest.index(after: close))
        }
        return nil
    }

    /// A length attribute's value in points: `800`, `800px`, ` 800.5`. Nil when
    /// it is not an absolute length (`100%`, a style, missing). The name must
    /// stand alone: `stroke-width` is not `width`, so the attribute cannot be
    /// the tail of a longer name.
    static func lengthAttribute(_ name: String, in tag: String) -> Double? {
        let pattern = "(?i)(?<![a-zA-Z0-9_-])\(name)\\s*=\\s*(\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else { return nil }
        let group = [2, 3, 4].compactMap { index -> String? in
            guard let range = Range(match.range(at: index), in: tag) else { return nil }
            return String(tag[range])
        }.first
        guard let group else { return nil }
        // A percentage is relative to something the viewBox cannot know: the
        // drawing is responsive, and injecting a viewBox would distort it.
        guard !group.contains("%") else { return nil }
        let digits = group.prefix { $0.isNumber || $0 == "." }
        return Double(digits)
    }

    static func number(_ value: Double) -> String {
        // The locale's decimal separator would put a comma in the viewBox,
        // which no SVG accepts; this never does.
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }
}

/// Shows the user a visual the model draws: a chart, diagram, plan or mockup as
/// SVG or HTML, rendered right in the chat. Without it, a model that could draw
/// could only describe its drawing, or post markup the user would have to read.
public struct ShowVisualTool: Tool {
    public init() {}

    public var spec: ToolSpec {
        ToolSpec(
            name: BuiltInTool.visual.rawValue,
            description:
                "Show the user a visual you draw: a chart, diagram, floor plan, mockup or image as SVG or HTML, rendered in the chat for them to see. Put the complete markup in `content`. Keep the drawing compact: a reply's token limit cuts off markup that runs long, and a cut-off call shows nothing, so prefer simple shapes and short text over dense markup. They see it as soon as you call this, so do not repeat the markup in your reply.",
            parameters: [
                "type": "object",
                "properties": [
                    "kind": [
                        "type": "string",
                        "enum": .array([.string("svg"), .string("html")]),
                        "description": "svg for images, diagrams and plans; html for a rich page. Guessed from the content when left out.",
                    ],
                    "title": ["type": "string", "description": "Short name for the visual, e.g. \"Floor plan\""],
                    "content": ["type": "string", "description": "The complete SVG or HTML markup, in one call"],
                ],
                "required": ["content"],
            ])
    }

    public func summary(for arguments: JSONValue) -> String {
        let title = arguments["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bounded = String(title.prefix(VisualArtifact.maximumTitleCharacters))
        return bounded.isEmpty ? "Drew a visual" : "Drew “\(bounded)”"
    }

    public func call(_ arguments: JSONValue) async -> ToolResult {
        let artifact: VisualArtifact
        do {
            artifact = try VisualArtifact.artifact(from: arguments)
        } catch {
            return .error("\(error) Fix `content` and call again.")
        }
        let named = artifact.title == "Image" || artifact.title == "Visual"
        return ToolResult(
            named
            ? "Shown \(artifact.kind.article) to the user in the chat. They can see it now; do not repeat the markup in your reply."
            : "Shown \(artifact.kind.article) “\(artifact.title)” to the user in the chat. They can see it now; do not repeat the markup in your reply.")
    }
}