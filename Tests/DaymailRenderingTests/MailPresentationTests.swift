import Foundation
import DaymailBridge
import SwiftUI
import XCTest

final class MailPresentationTests: XCTestCase {
    private let documentID = "7E411F09-B4D6-49E7-A670-25BE9E5BB7C1"

    @MainActor
    func testNativeExcerptAppearsBeforeFirstHTMLLayoutAndResetsForAnotherMessage() async throws {
        var mail = MessageItem()
        mail.body = String(repeating: "A line of synthetic mail.\n", count: 600)
        mail.htmlBody = "<div>Rendered text</div>"
        func body(_ item: MessageItem, hidesHistory: Bool = false) -> some View {
            MessageBody(message: item, display: .constant(MessageDisplayState(visualStyle: .reader)),
                        compose: { _ in }, earlierSnippet: hidesHistory ? "Earlier message" : nil,
                        compactPreview: true)
                .frame(width: 350).fixedSize(horizontal: false, vertical: true)
        }
        let host = NSHostingView(rootView: body(mail))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        // The main actor hasn't yielded to WebKit. Only a bounded native excerpt can be visible yet.
        XCTAssertTrue((65...180).contains(host.fittingSize.height))
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while host.fittingSize.height >= 65, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue((1..<65).contains(host.fittingSize.height), "Only the single formatted line should remain.")

        mail.id = UUID().uuidString
        host.rootView = body(mail)
        XCTAssertTrue((65...180).contains(host.fittingSize.height))
        // A flattened plain-text alternative may contain text hidden by an HTML quote marker.
        host.rootView = body(mail, hidesHistory: true)
        XCTAssertLessThan(host.fittingSize.height, 65)
    }

    func testOriginalKeepsNewsletterDesignAndBothStylesKeepItsCallToAction() throws {
        let html = """
            <html><head><style>
            body { color:#102333; }
            .offer { background-color:#d6e89b; font-family:'Georgia', serif; border-radius:8px; }
            @media screen and (max-width: 500px) { .column { width:100% !important; display:block; } }
            </style></head>
            <body bgcolor="#f4f4ef"><table role="presentation" width="640"><tr><td class="column">
            <a class="offer" href="https://example.test/Shop?edition=10&amp;item=2" target="_blank">
            <img src="cid:catalog-logo" width="70" alt="Catalog"/>See this edition</a>
            </td></tr></table></body></html>
            """
        for style in [MailVisualStyle.original, .reader] {
            let result = try MailHTMLPresentation.prepare(html, style: style, documentID: documentID)
            let tree = try XMLDocument(xmlString: "<root>" + result.fragment + "</root>")
            let cta = try XCTUnwrap(try tree.nodes(forXPath: "//a").first as? XMLElement)
            XCTAssertEqual(cta.attribute(forName: "href")?.stringValue, "https://example.test/Shop?edition=10&item=2")
            XCTAssertNil(cta.attribute(forName: "target"))
            XCTAssertTrue(cta.stringValue?.contains("See this edition") == true)
            let image = try XCTUnwrap(try cta.nodes(forXPath: "./img").first as? XMLElement)
            XCTAssertEqual(image.attribute(forName: "alt")?.stringValue, "Catalog")
            XCTAssertEqual(result.images, ["0": "cid:catalog-logo"])
            if style == .original {
                XCTAssertTrue(result.fragment.contains("background-color:#f4f4ef"))
                XCTAssertTrue(result.stylesheet.contains("#daymail-message .daymail-body{color:#102333}"))
                XCTAssertTrue(result.stylesheet.contains("font-family:'Georgia', serif"))
                XCTAssertTrue(result.stylesheet.contains("background-color:#d6e89b"))
                XCTAssertTrue(result.stylesheet.contains("@media screen and (max-width: 500px)"))
                XCTAssertTrue(result.stylesheet.contains("#daymail-message .column{width:100% !important;display:block}"))
            } else {
                XCTAssertFalse(result.stylesheet.contains("#d6e89b"))
                XCTAssertFalse(result.fragment.contains("background-color:#f4f4ef"))
                XCTAssertTrue(result.fragment.contains("class=\"layout\""))
            }
        }
    }

    func testEveryImageReferenceUsesTheCurrentDocumentIncludingCSSAndResponsiveImages() throws {
        let html = """
            <style>.masthead {background-image: url("https://images.example.test/Cover(1).JPG");}</style>
            <table><tr><td class="masthead" background="https://images.example.test/Tile.png">Summer</td></tr></table>
            <div style="background: #ccc url('https://images.example.test/Banner.PNG') center / cover;">
            <picture><source media="(max-width:450px)" srcset="https://images.example.test/Small.jpg 1x">
            <img src="cid:Cover" srcset="cid:Cover 1x, https://images.example.test/Retina.jpg 2x" alt="Garden"/></picture>
            </div>
            """
        let result = try MailHTMLPresentation.prepare(html, style: .original, documentID: documentID)
        XCTAssertEqual(Set(result.images.values), [
            "https://images.example.test/Cover(1).JPG", "https://images.example.test/Tile.png", "https://images.example.test/Banner.PNG",
            "https://images.example.test/Small.jpg", "https://images.example.test/Retina.jpg", "cid:Cover"
        ])
        let content = result.fragment + result.stylesheet
        XCTAssertFalse(content.contains("images.example.test"))
        XCTAssertFalse(content.contains("cid:"))
        for key in result.images.keys {
            XCTAssertTrue(content.contains("daymail-image://" + documentID.lowercased() + "/" + key))
        }
        let tree = try XMLDocument(xmlString: "<root>" + result.fragment + "</root>")
        let srcset = try XCTUnwrap(try tree.nodes(forXPath: "//img/@srcset").first?.stringValue)
        XCTAssertTrue(srcset.contains(" 1x, "))
        XCTAssertTrue(srcset.hasSuffix(" 2x"))
    }

    func testImageOnlyMessagesRetainContentAndCorruptSourcesLeaveAltText() throws {
        for style in [MailVisualStyle.original, .reader] {
            let imageOnly = try MailHTMLPresentation.prepare("<div><img src='cid:LOGO@host'></div>", style: style, documentID: documentID)
            XCTAssertEqual(imageOnly.images, ["0": "cid:LOGO@host"])
            XCTAssertTrue(imageOnly.fragment.contains("<img "))
            let unsupported = try MailHTMLPresentation.prepare("""
                <style>@import url(https://external.example.test/styles);</style>
                <img alt="Edition" src="data:image/png;base64,invalid!"/>
                <a href="file:///example">Manual</a><a href="mailto:contact@example.test">Contact</a>
                <img src="data:image/svg+xml;base64,PHN2Zy8+" alt="Diagram"/>
                <img src="cid:" alt="Missing"/><iframe src="https://external.example.test/"></iframe>
                """, style: style, documentID: documentID)
            XCTAssertTrue(unsupported.images.isEmpty)
            XCTAssertTrue(unsupported.fragment.contains("Edition"))
            XCTAssertTrue(unsupported.fragment.contains("Diagram"))
            XCTAssertTrue(unsupported.fragment.contains("Missing"))
            XCTAssertTrue(unsupported.fragment.contains("href=\"mailto:contact@example.test\""))
            XCTAssertFalse(unsupported.fragment.contains("file:"))
            XCTAssertFalse(unsupported.fragment.contains("<iframe"))
            XCTAssertFalse(unsupported.stylesheet.contains("external.example.test"))
        }
    }

    func testLargeInlineImageURLStaysInResourceTable() throws {
        let encoded = Data(repeating: 0x7f, count: 384 * 1024).base64EncodedString()
        let url = "data:image/png;base64," + encoded
        let result = try MailHTMLPresentation.prepare("<div style=\"background-image:url('\(url)')\">Banner</div>",
                                                      style: .original, documentID: documentID)
        XCTAssertEqual(result.images, ["0": url])
        XCTAssertLessThan(result.fragment.utf8.count, 1_000)
    }
}
