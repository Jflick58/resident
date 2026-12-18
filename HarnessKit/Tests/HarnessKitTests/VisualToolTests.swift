import Foundation
import Testing

@testable import HarnessKit

struct VisualArtifactTests {
    static let square = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10" fill="tomato"/></svg>"#

    @Test func acceptsAPlainSVG() throws {
        let artifact = try VisualArtifact(kind: .svg, title: "Square", content: Self.square)
        #expect(artifact.kind == .svg)
        #expect(artifact.title == "Square")
        #expect(artifact.markup.contains("<svg"))
        #expect(artifact.markup.contains("tomato"))
    }

    @Test func acceptsAnHTMLFragment() throws {
        let artifact = try VisualArtifact(kind: .html, title: "Card", content: "<div class=\"card\"><h1>Hello</h1></div>")
        #expect(artifact.kind == .html)
        #expect(artifact.markup.contains("<h1>"))
    }

    @Test func rejectsPlainText() {
        #expect(throws: VisualArtifact.Failure.self) {
            _ = try VisualArtifact(kind: .svg, title: "", content: "just words, no markup")
        }
    }

    @Test func rejectsNonSVGWhenSVGIsAskedFor() {
        #expect(throws: VisualArtifact.Failure.self) {
            _ = try VisualArtifact(kind: .svg, title: "", content: "<div>not an svg</div>")
        }
    }

    @Test func rejectsEmptyContent() {
        #expect(throws: VisualArtifact.Failure.self) {
            _ = try VisualArtifact(kind: .svg, title: "", content: "   \n ")
        }
    }

    @Test func rejectsOverlongContent() {
        #expect(throws: VisualArtifact.Failure.self) {
            _ = try VisualArtifact(
                kind: .svg, title: "", content: "<svg>" + String(repeating: "x", count: VisualArtifact.maximumCharacters + 1))
        }
    }

    @Test func givesAnUntitledVisualAName() throws {
        #expect(try VisualArtifact(kind: .svg, title: "  ", content: Self.square).title == "Image")
        #expect(try VisualArtifact(kind: .html, title: "", content: "<p>x</p>").title == "Visual")
    }

    @Test func keepsATitleWithinItsBound() throws {
        // The title rides in the cache key, the card's header and the result
        // the model reads back, and a reply can write one as long as a book:
        // it is trimmed and cut to the bound now, so none of those grows
        // with it.
        let long = String(repeating: "x", count: 5_000)
        let artifact = try VisualArtifact(kind: .svg, title: long, content: Self.square)
        #expect(artifact.title.count == VisualArtifact.maximumTitleCharacters)
        // Trimmed before the cut, so whitespace ahead of the words does not
        // push the words past the bound.
        let padded = String(repeating: "\n", count: 5_000) + "Chart"
        let named = try VisualArtifact(kind: .html, title: padded, content: "<div>x</div>")
        #expect(named.title == "Chart")
        // The chat line reads the title straight from the arguments: cut
        // there too.
        let summary = ShowVisualTool().summary(for: ["title": .string(long)])
        #expect(summary == "Drew “" + String(repeating: "x", count: VisualArtifact.maximumTitleCharacters) + "”")
    }

    @Test func unwrapsMarkdownFences() throws {
        let fenced = "```svg\n" + Self.square + "\n```"
        let artifact = try VisualArtifact(kind: .svg, title: "", content: fenced)
        #expect(!artifact.markup.contains("```"))
        #expect(artifact.markup.hasPrefix("<svg"))
    }

    @Test func unwrapsFencesClosedWithCarriageReturns() throws {
        // A reply can end its lines with the pair, and the String's own
        // regex reading takes the pair as one piece it cannot split between
        // the whitespace run and the newline: the opening fence was missed
        // and the language tag rode on top of the drawing. The patterns are
        // read with the regex engine itself now.
        let fenced = "```svg\r\n" + Self.square + "\r\n```"
        let artifact = try VisualArtifact(kind: .svg, title: "", content: fenced)
        #expect(!artifact.markup.contains("```"))
        #expect(artifact.markup.hasPrefix("<svg"))
    }

    @Test func aWallOfWhitespaceDoesNotStallTheUnfence() {
        // The closing fence was read by a pattern whose `\s*` backtracks over
        // the whole run from every position it tries when no ``` is there to
        // close it: at the size a reply can reach that held the main thread
        // for minutes. The last ``` is looked for directly now, and a wall
        // with no fence in it goes through in a blink.
        let wall = "a" + String(repeating: " ", count: VisualArtifact.maximumCharacters - 2) + "b"
        #expect(wall.count == VisualArtifact.maximumCharacters)
        let started = Date()
        let unfenced = VisualArtifact.unfence(wall)
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 2.0, "Unfencing the wall took \(elapsed) seconds")
        // No fence and nothing to trim: the wall comes back as it went.
        #expect(unfenced == wall)
    }

    @Test func aClosingFenceOnlyGoesWhenNothingButWhitespaceFollows() throws {
        // The last ``` closes the block only when the rest is whitespace: a
        // ``` with words after it is content, not a closing fence, and stays.
        let closed = try VisualArtifact(kind: .html, title: "", content: "<div>x</div>\n``` ")
        #expect(!closed.markup.contains("```"))
        let kept = try VisualArtifact(kind: .html, title: "", content: "<div>x</div>\n``` still here")
        #expect(kept.markup.contains("still here"))
    }

    @Test func removesScriptElements() throws {
        let artifact = try VisualArtifact(
            kind: .html, title: "", content: #"<div>Hi</div><script>steal(document.cookie)</script>"#)
        #expect(!artifact.markup.contains("script"))
        #expect(!artifact.markup.contains("cookie"))
        #expect(artifact.markup.contains("Hi"))
    }

    @Test func removesEventHandlers() throws {
        let artifact = try VisualArtifact(
            kind: .html, title: "", content: #"<div onclick="alert(1)" ONLOAD='x()'>Hi</div>"#)
        #expect(!artifact.markup.lowercased().contains("onclick"))
        #expect(!artifact.markup.lowercased().contains("onload"))
        #expect(artifact.markup.contains("Hi"))
    }

    @Test func removesJavascriptURLs() throws {
        let quoted = try VisualArtifact(
            kind: .html, title: "", content: #"<a href="javascript:alert(1)">x</a>"#)
        #expect(!quoted.markup.lowercased().contains("javascript:"))
        let unquoted = try VisualArtifact(kind: .html, title: "", content: #"<a href=javascript:alert(1)>x</a>"#)
        #expect(!unquoted.markup.lowercased().contains("javascript:"))
    }

    @Test func removesEntityObfuscatedJavascriptURLs() throws {
        let artifact = try VisualArtifact(
            kind: .html, title: "", content: #"<a href="&#106;avascript:alert(1)">x</a>"#)
        #expect(!artifact.markup.contains("avascript:"))
    }

    @Test func removesEmbeddedPages() throws {
        let artifact = try VisualArtifact(
            kind: .html, title: "",
            content: #"<div>Hi</div><iframe src="https://evil.example"></iframe><object data="x"></object>"#)
        #expect(!artifact.markup.lowercased().contains("iframe"))
        #expect(!artifact.markup.lowercased().contains("object"))
        #expect(artifact.markup.contains("Hi"))
    }

    @Test func removesForeignObjectFromSVG() throws {
        let artifact = try VisualArtifact(
            kind: .svg, title: "",
            content: #"<svg><foreignObject><div onclick="x()">inside</div></foreignObject><circle r="4"/></svg>"#)
        #expect(!artifact.markup.contains("foreignObject"))
        #expect(!artifact.markup.contains("onclick"))
        #expect(artifact.markup.contains("<circle"))
    }

    @Test func anUnclosedRawTextElementDoesNotSwallowThePage() throws {
        // The parser reads everything between an opening and its closing tag
        // as text: an unclosed textarea, title or the like would swallow the
        // rest of the page, the wrapper's measuring script included. The
        // unclosed openings go; their content stays as text.
        let unclosed = try VisualArtifact(
            kind: .html, title: "", content: "<div>Hi</div><textarea>never closed")
        #expect(!unclosed.markup.lowercased().contains("<textarea"))
        #expect(unclosed.markup.contains("never closed"))
        // plaintext never closes: its opening goes the same way.
        let plain = try VisualArtifact(
            kind: .html, title: "", content: "<div>Hi</div><plaintext>all text now")
        #expect(!plain.markup.lowercased().contains("<plaintext"))
        #expect(plain.markup.contains("all text now"))
    }

    @Test func aPairedRawTextElementStaysAndWhatItHidesGoes() throws {
        // A paired opening swallows nothing: it stays, parser and all. But
        // what an unclosed one would have hidden is markup: the raw text pass
        // runs first, and a script an unclosed textarea held goes like any
        // other.
        let paired = try VisualArtifact(
            kind: .html, title: "", content: "<div>Hi</div><textarea>a</textarea>")
        #expect(paired.markup.lowercased().contains("<textarea>"))
        let hidden = try VisualArtifact(
            kind: .html, title: "", content: "<div>Hi</div><textarea>x<script>steal()</script>")
        #expect(!hidden.markup.lowercased().contains("script"))
        #expect(hidden.markup.contains("Hi"))
    }

    @Test func aClosingTagTheParserWouldNotAcceptDoesNotCloseThePair() throws {
        // The character between a closing tag's name and its bracket is not
        // whitespace to the parser: HTML ends a closing tag with tab, LF, FF,
        // CR or space, and a NBSP written there grows the tag's name instead.
        // A pair "closed" with one of them stays open in the browser and
        // swallows the rest of the page, the wrapper's measuring script
        // included, so the tidy has to read the same narrow set.
        let artifact = try VisualArtifact(
            kind: .html, title: "",
            content: "<div>Hi</div><textarea>a</textarea\u{00A0}><script>steal()</script>")
        #expect(!artifact.markup.lowercased().contains("<textarea"),
                "a closing tag the parser would not accept kept the pair open: \(artifact.markup)")
        #expect(!artifact.markup.lowercased().contains("script"))
        #expect(artifact.markup.contains("Hi"))
    }

    @Test func anUnterminatedStartTagCannotFuseWithTheWrappersScript() throws {
        // The payload's `<script` never closes: left in the page it swallows
        // the wrapper's own measuring `<script nonce=…>` as its attributes and
        // hands that nonce to whatever the tag points at. The tag and
        // everything after it go, the drawing before it stays.
        let artifact = try VisualArtifact(
            kind: .html, title: "", content: "<p>hi</p><script src=http://127.0.0.1:8799/x.js")
        #expect(artifact.markup.contains("<p>hi</p>"))
        #expect(!artifact.markup.lowercased().contains("<script"))
        #expect(!artifact.markup.contains("127.0.0.1"))
        // The broken tail can hide inside a quoted attribute: the whole
        // unterminated tag goes from its own bracket, quote-aware.
        let nested = try VisualArtifact(
            kind: .html, title: "", content: "<p>ok</p><div title=\"x <script y")
        #expect(nested.markup.contains("ok"))
        #expect(!nested.markup.lowercased().contains("script"))
        // Not only scripts: any start tag with no `>` to close it goes.
        let iframe = try VisualArtifact(
            kind: .html, title: "", content: "<div>Hi</div><iframe src=\"https://evil.example/x\"")
        #expect(iframe.markup.contains("Hi"))
        #expect(!iframe.markup.lowercased().contains("<iframe"))
        let bare = try VisualArtifact(kind: .html, title: "", content: "<div>Hi</div><br")
        #expect(bare.markup.contains("Hi"))
        #expect(!bare.markup.lowercased().contains("<br"))
    }

    @Test func aClosedTagWithABracketInsideItsValueIsLeftAlone() throws {
        // The bracket inside the quoted value does not close the tag and the
        // bracket after the value is not a stray one: the tag is closed and
        // the text after it, `<` and all, is untouched.
        let text = "<div title=\"x > y\">kept</div> a < b"
        let artifact = try VisualArtifact(kind: .html, title: "", content: text)
        #expect(artifact.markup == text)
    }

    @Test func worksOutTheKindFromTheArguments() throws {
        let svg = try VisualArtifact.artifact(from: ["content": .string(Self.square)])
        #expect(svg.kind == .svg)
        let html = try VisualArtifact.artifact(from: ["content": .string("<p>page</p>"), "kind": .string("html")])
        #expect(html.kind == .html)
        let named = try VisualArtifact.artifact(from: ["content": .string("<p>x</p>"), "kind": .string("PLAN")])
        #expect(named.kind == .html)
    }

    @Test func theSameInputCleansToTheSameArtifact() throws {
        // The chat re-renders with every batch of tokens and the cleaning is
        // kept per input: the same call cleans to the same artifact, and the
        // title is part of the key, not forgotten by it.
        let first = try VisualArtifact(kind: .html, title: "Card", content: "<div>Hi</div><script>x</script>")
        let again = try VisualArtifact(kind: .html, title: "Card", content: "<div>Hi</div><script>x</script>")
        #expect(first == again)
        let titled = try VisualArtifact(kind: .html, title: "Other", content: "<div>Hi</div><script>x</script>")
        #expect(titled.title == "Other")
        #expect(titled.markup == first.markup)
    }

    @Test func theCacheKeyTellsTitlesAndContentsApart() throws {
        // The key joined kind, title and content, and a title holding the
        // separator landed on another input's key: "A|B" with "<div>one</div>"
        // and "A" with "B|<div>one</div>" spelled the same key, so the second
        // call was handed the first's artifact. The title's length now prefixes
        // it, so the two inputs stay distinct.
        let first = try VisualArtifact(kind: .html, title: "A|B", content: "<div>one</div>")
        let second = try VisualArtifact(kind: .html, title: "A", content: "B|<div>one</div>")
        #expect(first.title == "A|B")
        #expect(second.title == "A")
        #expect(first.markup == "<div>one</div>")
        #expect(second.markup == "B|<div>one</div>")
    }

    @Test func aWallOfUnclosedTagsDoesNotStallTheCleaning() {
        // The cleaning patterns ran their `[^>]*` to the end of the text from
        // every open tag they met when no `>` followed: at this size the
        // scan held the main thread for seconds. The scans are direct now,
        // and the wall goes through in a blink. Nothing in it is a complete
        // tag, so the unterminated pass takes the whole wall with it: there
        // is nothing to fuse with the page's own script, and nothing to show.
        let wall = "</script>" + String(repeating: "<script", count: 8_569)
        #expect(wall.count <= VisualArtifact.maximumCharacters)
        let started = Date()
        let cleaned = VisualArtifact.sanitize(wall, kind: .html)
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 2.0, "Cleaning the wall took \(elapsed) seconds")
        #expect(cleaned == "</script>")
    }

    @Test func aWallOfUnclosedSvgTagsDoesNotStallTheViewBoxScan() {
        // The viewBox scan read the first `<svg` start tag by pattern too,
        // and the same wall of open tags stalled it just as long. The wall
        // has no complete tag: the unterminated pass empties it.
        let wall = String(repeating: "<svg", count: 15_000)
        #expect(wall.count <= VisualArtifact.maximumCharacters)
        let started = Date()
        let cleaned = VisualArtifact.sanitize(wall, kind: .svg)
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 2.0, "Cleaning the wall took \(elapsed) seconds")
        #expect(cleaned.isEmpty)
    }

    // MARK: Review: handler spellings and ordinary text

    @Test func removesHandlersInEverySpelling() throws {
        // A slash or nothing between two attributes is still a separator to an
        // HTML parser, and a handler written that way runs like any other.
        let artifact = try VisualArtifact(
            kind: .html, title: "",
            content: #"<img src="x"onerror=alert(1)><svg/onload=alert(2)><div onclick="a">Hi</div>"#)
        let markup = artifact.markup.lowercased()
        #expect(!markup.contains("onerror"))
        #expect(!markup.contains("onload"))
        #expect(!markup.contains("onclick"))
        #expect(artifact.markup.contains("Hi"))
    }

    @Test func aGluedFragmentDoesNotBecomeAHandler() throws {
        // A pass replaces a match with a space, and the space glues what a
        // match leaves behind onto what follows: `onerror/onerror=z=JS` came
        // out as `onerror =JS`, which an HTML parser reads as the real
        // handler `onerror="JS"` on an element that fires. The glued form
        // matches again, so the pass runs until the output is stable.
        for content in [
            "<img src=x onerror/onerror=z=window.__pwned=1>",
            "<img src=x onerror\u{A0}onerror=z=window.__pwned=1>",
        ] {
            let artifact = try VisualArtifact(kind: .html, title: "", content: content)
            let markup = artifact.markup.lowercased()
            #expect(!markup.contains("onerror"), "\(content) kept a handler: \(artifact.markup)")
            #expect(!markup.contains("pwned"), "\(content) kept the payload: \(artifact.markup)")
            #expect(artifact.markup.contains("<img"), "\(content) lost the tag")
        }
    }

    @Test func keepsOrdinaryTextThatHasEqualsSigns() throws {
        // The old handler regex ate any "on… =" outside tags too, cutting the
        // text and its closing tag away.
        let artifact = try VisualArtifact(
            kind: .html, title: "", content: "<p>Set once = 3 and online = yes</p>")
        #expect(artifact.markup.contains("Set once = 3 and online = yes"))
    }

    @Test func keepsSvgLabelsThatHaveEqualsSigns() throws {
        let artifact = try VisualArtifact(
            kind: .svg, title: "",
            content: #"<svg viewBox="0 0 10 10"><text x="1" y="5">one = 1</text></svg>"#)
        #expect(artifact.markup.contains("one = 1"))
        #expect(artifact.markup.contains("</text>"))
    }

    @Test func keepsReadingTheTagPastAQuotedGreaterThan() throws {
        // A parser holds a quoted value open past a bracket inside it, so the
        // tag ends at the bracket outside the quotes and the handlers after
        // the fake bracket are attribute country like any other.
        let artifact = try VisualArtifact(
            kind: .html, title: "",
            content: #"<img src="a>b" onerror=alert(1)><div title=">" onclick="x">Hi</div>"#)
        let markup = artifact.markup.lowercased()
        #expect(!markup.contains("onerror"), "\(artifact.markup)")
        #expect(!markup.contains("onclick"), "\(artifact.markup)")
        #expect(artifact.markup.contains("Hi"))
    }

    @Test func keepsAnApostropheOutsideAValue() throws {
        // An apostrophe that does not open an attribute value is text: the
        // scan must not swallow the rest of the tag waiting for its pair.
        let artifact = try VisualArtifact(
            kind: .html, title: "", content: #"<div class=don't onload="x">Hi</div>"#)
        let markup = artifact.markup.lowercased()
        #expect(!markup.contains("onload"), "\(artifact.markup)")
        #expect(artifact.markup.contains("Hi"))
    }

    @Test func stillRemovesPairedElementsWhenTheyAreThere() throws {
        // The scan that removes paired elements is skipped when no closing tag
        // exists; when they exist, removal works as before.
        let artifact = try VisualArtifact(
            kind: .html, title: "",
            content: "<div>Hi</div><script>alert(1)</script><iframe src=\"x\"></iframe>")
        #expect(!artifact.markup.lowercased().contains("script"))
        #expect(!artifact.markup.lowercased().contains("iframe"))
        #expect(artifact.markup.contains("Hi"))
    }

    // MARK: Review: redirects and obfuscated schemes

    @Test func removesMetaRefreshInEverySpelling() throws {
        // Every meta element goes: the unquoted spelling of http-equiv=refresh
        // is one a deny-list regex kept missing.
        let quoted = try VisualArtifact(
            kind: .html, title: "",
            content: #"<div>Hi</div><meta http-equiv="refresh" content="0;url=https://evil.example">"#)
        #expect(!quoted.markup.lowercased().contains("<meta"))
        #expect(!quoted.markup.lowercased().contains("evil"))
        #expect(quoted.markup.contains("Hi"))
        let unquoted = try VisualArtifact(
            kind: .html, title: "",
            content: #"<div>Hi</div><meta http-equiv=refresh content=0;url=https://evil.example>"#)
        #expect(!unquoted.markup.lowercased().contains("<meta"))
        #expect(!unquoted.markup.lowercased().contains("evil"))
    }

    @Test func removesSchemesHiddenByEntitiesCaseOrWhitespace() throws {
        // A browser decodes entities and ignores case and stray characters
        // inside a scheme, so the check has to see what it sees. Each value
        // must come out as about:blank: an assertion on the spelling alone
        // would pass even when the entity split the scheme in two.
        for value in [
            "&#74;avascript:alert(1)", "java&#9;script:alert(1)", "JaVaScRiPt:alert(1)",
            "  javascript:alert(1)", "java&Tab;script:alert(1)", "java&NewLine;script:alert(1)",
            "&#74avascript:alert(1)", "javascript&#58alert(1)",
            "&#X6A;avascript:alert(1)", "&#X6A;&#X61;vascript:alert(1)",
            "data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==",
        ] {
            let artifact = try VisualArtifact(
                kind: .html, title: "", content: "<a href=\"\(value)\">x</a>")
            #expect(artifact.markup.contains("about:blank"), "\(value) survived as \(artifact.markup)")
        }
    }

    @Test func keepsOrdinaryURLs() throws {
        let artifact = try VisualArtifact(
            kind: .html, title: "",
            content: ##"<img src="https://example.com/a.png"><a href="#top">t</a><a href="/local">l</a>"##)
        #expect(artifact.markup.contains("https://example.com/a.png"))
        #expect(artifact.markup.contains(##"href="#top""##))
        #expect(artifact.markup.contains(##"href="/local""##))
    }

    @Test func decodesEveryEntityInAValue() throws {
        // Two entities in a row: the second one is found at a position the
        // first one's replacement had already moved, and missing it left a
        // javascript: scheme for the browser to decode.
        let artifact = try VisualArtifact(
            kind: .html, title: "", content: "<a href=\"&#106;&#97;vascript:alert(1)\">x</a>")
        #expect(artifact.markup.contains("about:blank"), "\(artifact.markup)")
    }

    @Test func survivesWideCharactersBeforeEntities() throws {
        // An emoji is one character but two UTF-16 units: converting a
        // position found in the original to an index in the shortened string
        // ran past its end and trapped the app. The value itself stays, as
        // an emoji before a scheme breaks the scheme in the browser too.
        let artifact = try VisualArtifact(
            kind: .html, title: "", content: "<a href=\"😀😀&#106;avascript:alert(1)\">x</a>")
        #expect(artifact.markup.contains("😀"), "\(artifact.markup)")
        let plain = try VisualArtifact(
            kind: .html, title: "", content: "<a href=\"😀&#65;\">x</a>")
        #expect(plain.markup.contains("😀"), "\(plain.markup)")
    }

    // MARK: Review: cropped SVGs

    @Test func addsViewBoxFromTheStatedSize() throws {
        // Fixed width and height without a viewBox crop the drawing to its
        // top-left corner when the card scales it down.
        let artifact = try VisualArtifact(
            kind: .svg, title: "",
            content: #"<svg width="800" height="600"><rect width="800" height="600"/></svg>"#)
        #expect(artifact.markup.contains(#"viewBox="0 0 800 600""#))
    }

    @Test func keepsAnExistingViewBox() throws {
        let artifact = try VisualArtifact(kind: .svg, title: "", content: Self.square)
        #expect(artifact.markup.contains(#"viewBox="0 0 10 10""#))
        #expect(artifact.markup.lowercased().components(separatedBy: "viewbox").count == 2)
    }

    @Test func leavesAnSvgWithNoStatedSizeAlone() throws {
        let artifact = try VisualArtifact(
            kind: .svg, title: "", content: #"<svg><circle r="4"/></svg>"#)
        #expect(!artifact.markup.lowercased().contains("viewbox"))
    }

    @Test func readsAPixelSuffixOnAStatedSize() throws {
        let artifact = try VisualArtifact(
            kind: .svg, title: "",
            content: #"<svg width="300px" height="200px"><rect/></svg>"#)
        #expect(artifact.markup.contains(#"viewBox="0 0 300 200""#))
    }

    @Test func readsTheStatedSizeNotAPresentationAttribute() throws {
        // stroke-width is not width: the hyphen is a word boundary to the old
        // pattern, so it read 3 as the width and distorted the drawing. The
        // real size now wins, and a lone stroke-width adds no viewBox.
        let artifact = try VisualArtifact(
            kind: .svg, title: "",
            content: #"<svg stroke-width="3" width="800" height="600"><rect/></svg>"#)
        #expect(artifact.markup.contains(#"viewBox="0 0 800 600""#))
        let noWidth = try VisualArtifact(
            kind: .svg, title: "",
            content: #"<svg stroke-width="3" height="600"><rect/></svg>"#)
        #expect(!noWidth.markup.lowercased().contains("viewbox"))
    }

    @Test func leavesAResponsiveWidthAlone() throws {
        // A percentage is relative to the page, not a stated pixel size: a
        // viewBox built from it would distort a drawing meant to scale.
        let artifact = try VisualArtifact(
            kind: .svg, title: "", content: #"<svg width="100%" height="600"><rect/></svg>"#)
        #expect(!artifact.markup.lowercased().contains("viewbox"))
    }

    @Test func numbersTheViewBoxWithoutALocale() {
        // A comma as the decimal separator makes the viewBox invalid and the
        // card blank, on any device not set to a dot locale.
        #expect(VisualArtifact.number(800) == "800")
        #expect(VisualArtifact.number(800.5) == "800.5")
        #expect(VisualArtifact.number(0.001) == "0.001")
    }
}

struct ShowVisualToolTests {
    static let barChart = #"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 40">
          <rect x="4" y="20" width="12" height="16" fill="steelblue"/>
          <rect x="24" y="8" width="12" height="28" fill="tomato"/>
          <text x="30" y="38" font-size="4">sales</text>
        </svg>
        """#

    @Test func showsAnSVGAndKeepsTheMarkupOutOfTheReply() async {
        let result = await ShowVisualTool().call(["content": .string(Self.barChart), "title": .string("Sales chart")])
        #expect(!result.isError)
        #expect(result.text.contains("Sales chart"))
        // The model must not be handed its own markup back: it costs context.
        #expect(!result.text.contains("<svg"))
        #expect(!result.text.contains("<rect"))
    }

    @Test func showsAnUntitledVisual() async {
        let result = await ShowVisualTool().call(["content": .string(Self.barChart)])
        #expect(!result.isError)
        #expect(result.text.contains("an SVG image"))
    }

    @Test func showsAnHTMLPage() async {
        let result = await ShowVisualTool().call(["kind": .string("html"), "content": .string("<h1>Hi</h1>"), "title": .string("Note")])
        #expect(!result.isError)
        #expect(result.text.contains("an HTML visual"))
    }

    @Test func missingContentIsAnError() async {
        let result = await ShowVisualTool().call(["title": "Nothing"])
        #expect(result.isError)
    }

    @Test func nonMarkupContentIsAnErrorTheModelCanFix() async {
        let result = await ShowVisualTool().call(["kind": .string("svg"), "content": .string("a drawing described in words")])
        #expect(result.isError)
        #expect(result.text.contains("SVG"))
        #expect(result.text.contains("call again"))
    }

    @Test func summaryNamesTheVisual() {
        let tool = ShowVisualTool()
        #expect(tool.summary(for: ["title": .string("Floor plan")]) == "Drew “Floor plan”")
        #expect(tool.summary(for: [:]) == "Drew a visual")
    }

    @Test func isDeclaredWithItsArguments() {
        let spec = ShowVisualTool().spec
        #expect(spec.name == "show_visual")
        #expect(spec.parameters["required"]?.arrayValue?.compactMap(\.stringValue) == ["content"])
        #expect(spec.description.contains("SVG"))
    }

    @Test func isOnTheBuiltInAgents() {
        #expect(HarnessPreset.assistant.tools.contains(.visual))
        #expect(HarnessPreset.coder.tools.contains(.visual))
        // The plain chat has no tools at all and stays that way.
        #expect(HarnessPreset.chat.tools.isEmpty)
    }

    // MARK: Review: calls cut off by the reply limit

    @Test func anEmptyCallSuggestsDrawingSmaller() async {
        // A server model whose arguments were cut off mid-call parses to an
        // empty object, so the message has to point at the truncation, not at
        // markup to fix.
        let result = await ShowVisualTool().call(["title": .string("Chart")])
        #expect(result.isError)
        #expect(result.text.lowercased().contains("cut off"))
        #expect(result.text.lowercased().contains("smaller"))
    }

    @Test func theDescriptionWarnsAboutDrawingSize() {
        // The character limit is far above what a reply's tokens carry, so the
        // description names the limit that actually bites.
        #expect(ShowVisualTool().spec.description.contains("token limit"))
    }
}

struct PresetVisualMigrationTests {
    /// A preset saved before Visuals existed: version 3, no `show_visual` in it.
    static let oldPreset = #"""
        {
          "id": "A0000000-0000-4000-8000-000000000001",
          "name": "Assistant",
          "symbol": "sparkles",
          "summary": "old",
          "systemPrompt": "old",
          "tools": ["web_search", "save_memory"],
          "connectors": [],
          "servers": [],
          "thinking": "low",
          "maxOutputTokens": 2048,
          "isBuiltIn": true,
          "version": 3
        }
        """#

    @Test func oldPresetsGainVisuals() throws {
        let preset = try JSONDecoder().decode(HarnessPreset.self, from: Data(Self.oldPreset.utf8))
        #expect(preset.tools.contains(.visual))
        #expect(preset.tools.count == 3)
    }

    @Test func toollessPresetsStayToolless() throws {
        let chatPreset = #"""
            {
              "id": "A0000000-0000-4000-8000-000000000003",
              "name": "Chat",
              "symbol": "bubble.left",
              "summary": "old",
              "systemPrompt": "old",
              "tools": [],
              "connectors": [],
              "servers": [],
              "thinking": "off",
              "maxOutputTokens": 2048,
              "isBuiltIn": true,
              "version": 3
            }
            """#
        let preset = try JSONDecoder().decode(HarnessPreset.self, from: Data(chatPreset.utf8))
        #expect(preset.tools.isEmpty)
    }

    @Test func currentPresetsKeepTheirTools() throws {
        let data = try JSONEncoder().encode(HarnessPreset.assistant)
        let preset = try JSONDecoder().decode(HarnessPreset.self, from: data)
        #expect(preset.tools.contains(.visual))
        // Encoded once, decoded again: no duplicate.
        let again = try JSONDecoder().decode(HarnessPreset.self, from: try JSONEncoder().encode(preset))
        #expect(again.tools.filter { $0 == .visual }.count == 1)
    }
}