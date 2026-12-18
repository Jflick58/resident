import Foundation
import Testing

@testable import HarnessKit

/// The page a visual is shown in is the layer that makes the cleaning a defence
/// in depth: whatever the sanitizer missed, the policy here runs no script,
/// loads nothing from anywhere and lets only the page's own report run.
struct VisualPageTests {
    static let artifact = try! VisualArtifact(kind: .html, title: "Card", content: "<div>Hi</div>")

    @Test func pageFencesEverythingByDefault() {
        let page = VisualPage.html(for: Self.artifact, nonce: "abc123")
        #expect(page.contains("Content-Security-Policy"))
        #expect(page.contains("default-src 'none'"))
    }

    @Test func pageAllowsOnlyItsStylesDataImagesAndItsOwnScript() {
        let page = VisualPage.html(for: Self.artifact, nonce: "abc123")
        // The drawing's own styles, images embedded in the markup, and the
        // reporting script — nothing else, remote loads included.
        #expect(page.contains("style-src 'unsafe-inline'"))
        #expect(page.contains("img-src data:"))
        #expect(page.contains("script-src 'nonce-abc123'"))
        #expect(page.contains(#"<script nonce="abc123">"#))
        // No inline-script allowance anywhere: handlers the markup brings never run.
        #expect(!page.contains("script-src 'unsafe-inline'"))
    }

    @Test func pageCarriesTheMarkup() {
        #expect(VisualPage.html(for: Self.artifact, nonce: "n").contains("<div>Hi</div>"))
    }

    @Test func aNonceOutsideTheCharsetCannotWriteThePolicy() {
        // The nonce goes into the policy and into an attribute: the quotes,
        // spaces and semicolons that could close either are gone, and what
        // remains is an inert nonce.
        let page = VisualPage.html(for: Self.artifact, nonce: "abc\"; script-src *")
        #expect(!page.contains("script-src *"))
        #expect(page.contains("Content-Security-Policy"))
    }

    @Test func anEmptyNonceBecomesAFreshOne() {
        // A policy naming an empty nonce would be no policy at all.
        let page = VisualPage.html(for: Self.artifact, nonce: ";;;")
        #expect(!page.contains("script-src 'nonce-';"))
        #expect(page.contains("script-src 'nonce-"))
    }

    @Test func pageReportsSizeAndWatchesForChanges() {
        // The height alone went stale when the card was resized or the phone
        // turned; the page now reports width too and re-reports on change.
        let page = VisualPage.html(for: Self.artifact, nonce: "n")
        #expect(page.contains("residentVisualSize"))
        #expect(page.contains("scrollWidth"))
        #expect(page.contains("clientWidth"))
        #expect(page.contains("ResizeObserver"))
        #expect(page.contains(#"addEventListener("resize""#))
    }

    @Test func anSvgGetsThePageThatScalesIt() {
        let svg = try! VisualArtifact(kind: .svg, title: "", content: "<svg viewBox=\"0 0 10 10\"></svg>")
        let page = VisualPage.html(for: svg, nonce: "n")
        #expect(page.contains("svg{display:block;max-width:100%;height:auto;}"))
    }
}
