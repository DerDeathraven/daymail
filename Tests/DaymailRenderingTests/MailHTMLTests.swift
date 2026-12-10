import Network
import Synchronization
import XCTest
import WebKit

final class MailHTMLTests: XCTestCase {
    private let newsletter = """
        <!doctype html><html><head><meta charset="iso-8859-1"></head><body>
        <div style="display:none;max-height:0;overflow:hidden">Inbox preview only</div>
        <table role="presentation" width="640" cellpadding="0" cellspacing="0"><tr><td style="padding:16px">
          <img alt="Atelier Linden" src="https://images.example.invalid/logo.png">
          <h1>Grüße aus der Werkstatt</h1>
          <p>In der Dezemberausgabe öffnen wir die Türen zur Druckwerkstatt.
          Papier, Farbe &amp; Zeit machen jeden Abzug zu einem Einzelstück.</p>
          <table role="presentation" width="600"><tr>
            <td width="300" valign="top" style="padding:8px"><h2>Im Atelier</h2>
            <p>Wie entsteht aus einer Bleistiftskizze ein fertiger Druck? Unsere neue Serie zeigt
            den Weg von der ersten Linie bis zur letzten Farbschicht.</p></td>
            <td width="300" valign="top" style="padding:8px"><h2>Am Wochenende</h2>
            <p>Am Samstag ist die Werkstatt geöffnet. Bringt ein eigenes Motiv mit oder
            schaut beim Drucken zu. Der Materialbeitrag beträgt 12 €.</p></td>
          </tr></table>
          <blockquote>„Die schönsten Linien entdeckt man erst auf dem Papier.“</blockquote>
          <p>Herzliche Grüße<br>Das Atelier-Team</p>
        </td></tr></table></body></html>
        """

    @MainActor
    func testNewsletterReflowsAndMeasuresItsContentInLightAndDark() async throws {
        let renderer = MailHTMLRenderer()
        let window = host(renderer, width: 680, height: 630, appearance: .aqua)
        defer { window.close() }
        var height: CGFloat = 0
        renderer.heightChanged = { height = $0 }
        try await renderer.display(newsletter, style: .reader)
        try await eventually("newsletter layout") {
            guard height > 0 else { return false }
            return (try? await renderer.webView.evaluateJavaScript("document.querySelector('blockquote') !== null")) as? Bool == true
        }
        let rendered = try await renderer.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
        XCTAssertTrue(rendered.contains("Grüße aus der Werkstatt"))
        XCTAssertTrue(rendered.contains("Papier, Farbe & Zeit"))
        XCTAssertTrue(rendered.contains("12 €"))
        let logoAlt = try await renderer.webView.evaluateJavaScript("document.querySelector('img')?.alt")
        XCTAssertEqual(logoAlt as? String, "Atelier Linden")
        XCTAssertFalse(rendered.contains("Inbox preview only"))
        let readableHierarchy = try await renderer.webView.evaluateJavaScript("""
            const title = document.querySelector('h1'), lead = document.querySelector('p');
            parseFloat(getComputedStyle(title).fontSize) > parseFloat(getComputedStyle(lead).fontSize)
              && lead.getBoundingClientRect().top > title.getBoundingClientRect().bottom
            """) as? Bool
        XCTAssertEqual(readableHierarchy, true, "The title and first paragraph should have a visible hierarchy and spacing.")
        try await assertFits(renderer)
        try await snapshot(renderer, named: "Newsletter · desktop light")
        let wideHeight = height

        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 320, height: 800))
        try await eventually("height after reflow") { height > wideHeight + 10 }
        try await assertFits(renderer)
        let secondBelowFirst = try await renderer.webView.evaluateJavaScript("""
            const headings = [...document.querySelectorAll('h2')];
            headings.length === 2 && headings[1].getBoundingClientRect().top > headings[0].getBoundingClientRect().bottom
            """) as? Bool
        XCTAssertEqual(secondBelowFirst, true, "Newsletter columns should read top to bottom in a narrow pane.")
        try await snapshot(renderer, named: "Newsletter · narrow dark")

        try await renderer.display("<p>Danke für Ihre Nachricht.</p>")
        try await eventually("height of the replacement message") { height > 0 && height < wideHeight }
    }

    @MainActor
    func testReceiptKeepsItsColumnsAndReadableAmountsAtNarrowWidth() async throws {
        let renderer = MailHTMLRenderer()
        let window = host(renderer, width: 320, height: 380, appearance: .aqua)
        defer { window.close() }
        try await renderer.display("""
            <h1>Receipt</h1><p>Thank you for visiting the print studio.</p>
            <table width="620"><thead><tr><th>Item</th><th align="right">Amount</th></tr></thead><tbody>
              <tr><td>Archival paper set</td><td align="right" style="padding: 6px">24,00 €</td></tr>
              <tr><td colspan="2"><strong>Payment received</strong></td></tr>
            </tbody></table>
            """, style: .reader)
        try await eventually("receipt table") {
            (try? await renderer.webView.evaluateJavaScript("document.querySelector('strong')?.textContent === 'Payment received'")) as? Bool == true
        }
        try await assertFits(renderer)
        let correct = try await renderer.webView.evaluateJavaScript("""
            const price = [...document.querySelectorAll('td')].find(cell => cell.textContent.includes('24,00 €'));
            const item = price?.previousElementSibling;
            !!item && price.getBoundingClientRect().left >= item.getBoundingClientRect().right - 1
              && getComputedStyle(price).textAlign === 'right' && parseFloat(getComputedStyle(price).paddingLeft) > 0
              && document.querySelector('td[colspan="2"]') !== null
            """) as? Bool
        XCTAssertEqual(correct, true, "Labels and prices should occupy aligned cells in the same row.")
        try await snapshot(renderer, named: "Receipt · narrow light")
    }

    @MainActor
    private func host(_ renderer: MailHTMLRenderer, width: CGFloat, height: CGFloat,
                      appearance: NSAppearance.Name) -> NSWindow {
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = renderer.webView
        renderer.webView.frame = frame
        return window
    }

    @MainActor
    private func eventually(_ description: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out waiting for \(description)")
    }

    @MainActor
    private func assertFits(_ renderer: MailHTMLRenderer, file: StaticString = #filePath, line: UInt = #line) async throws {
        let fits = try await renderer.webView.evaluateJavaScript(
            "document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1"
        ) as? Bool
        XCTAssertEqual(fits, true, "All message content should fit the reader width.", file: file, line: line)
    }

    @MainActor
    private func snapshot(_ renderer: MailHTMLRenderer, named name: String) async throws {
        let image = try await renderer.webView.takeSnapshot(configuration: nil)
        let data = try XCTUnwrap(image.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 4_000, "The snapshot should contain rendered message content.")
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testPreservesContentAndStripsActiveElementsAndAttributes() throws {
        let html = """
            <html><body><h2 style="background:url(//beacon.invalid)">Delivery</h2>
            <table><tr><td>Two &amp; three</td></tr></table><a href="https://beacon.invalid">Receipt</a>
            <script>window.injected=true</script><form><input type="text"></form></body></html>
            """
        func fragment(_ html: String) throws -> String {
            try MailHTMLPresentation.prepare(html, style: .reader, documentID: "test").fragment
        }
        let result = try fragment(html)
        let parsed = try XMLDocument(xmlString: "<root>" + result + "</root>")
        XCTAssertEqual(try parsed.nodes(forXPath: "//h2").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), "Delivery")
        XCTAssertEqual(try parsed.nodes(forXPath: "//td").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), "Two & three")
        XCTAssertTrue(result.contains("Receipt"))
        XCTAssertEqual(try parsed.nodes(forXPath: "//a/@href").first?.stringValue, "https://beacon.invalid")
        XCTAssertFalse(result.contains("url(//beacon.invalid)"))
        XCTAssertFalse(result.contains("script"))
        XCTAssertFalse(result.contains("<form"))
        let visible = try fragment("<div aria-hidden='true'>Edition 12</div><p>&nbsp;&#8203;</p>")
        XCTAssertTrue(visible.contains("Edition 12"))
        XCTAssertFalse(visible.contains("<p>"))
        XCTAssertThrowsError(try fragment("<div hidden>Preview</div><img width='1' height='1'>"))
        XCTAssertThrowsError(try fragment("<!ENTITY f SYSTEM 'file:///etc/hosts'><p>&f;</p>"))
    }

    func testReplyHistoryFoldsMarkedHTMLAndKeepsInlineAnswersInBothStyles() throws {
        let fixtures = [
            """
            <div class="gmail_quote"><div class="gmail_attr">On Monday, Alex wrote:</div>
            <blockquote class="gmail_quote">Old first question<img src="https://example.invalid/quoted.png"></blockquote>
            <div>New first answer</div><blockquote class="gmail_quote">Old second question</blockquote>
            <div>New last answer</div></div>
            """,
            """
            <p>New first answer</p><div>Am Montag schrieb <a href="mailto:alex@example.invalid">Alex</a>:</div><br>
            <blockquote type="cite">Old first question<blockquote type="cite">Old second question</blockquote>
            <img src="https://example.invalid/quoted.png"></blockquote><p>New last answer</p>
            """,
            """
            <p>New first answer</p><div id="divRplyFwdMsg"><b>From:</b> Alex<br><b>Sent:</b> Monday<br>
            <b>To:</b> Sam<br><b>Subject:</b> Old questions</div>
            <div><p>Old first question</p><img src="https://example.invalid/quoted.png"><p>Old second question</p></div>
            <p>New last answer</p>
            """
        ]
        for html in fixtures {
            for style in [MailVisualStyle.original, .reader] {
                let folded = try MailHTMLPresentation.prepare(html, style: style, documentID: "fold", hidesQuotedHistory: true)
                XCTAssertTrue(folded.didHideQuotedHistory)
                XCTAssertTrue(folded.fragment.contains("New first answer"))
                XCTAssertTrue(folded.fragment.contains("New last answer"))
                XCTAssertFalse(folded.fragment.contains("Old "))
                XCTAssertFalse(folded.fragment.contains("Alex"))
                XCTAssertTrue(folded.images.isEmpty)
                let original = try MailHTMLPresentation.prepare(html, style: style, documentID: "original")
                XCTAssertFalse(original.didHideQuotedHistory)
                XCTAssertTrue(original.fragment.contains("Old first question"))
                XCTAssertTrue(original.fragment.contains("Old second question"))
                XCTAssertEqual(Array(original.images.values), ["https://example.invalid/quoted.png"])
            }
        }
    }

    func testQuoteOnlyForwardsAndOrdinaryHTMLQuotationsStayVisible() throws {
        let fixtures = [
            "<div>On Monday, Alex wrote:</div><blockquote type='cite'>Keep this passage</blockquote>",
            "<p>Today’s reading</p><blockquote>Keep this passage</blockquote>",
            "<p>For your information</p><div>Begin forwarded message:</div><blockquote type='cite'>Keep this passage</blockquote>",
            "<p>For your information</p><div class='gmail_quote'>---------- Forwarded message ---------<br>Keep this passage</div>",
            "<p>Today’s reading</p><div id='divRplyFwdMsg'>Custom label</div><p>Keep this passage</p>"
        ]
        for html in fixtures {
            let result = try MailHTMLPresentation.prepare(html, style: .reader, documentID: "keep", hidesQuotedHistory: true)
            XCTAssertFalse(result.didHideQuotedHistory)
            XCTAssertTrue(result.fragment.contains("Keep this passage"))
        }
    }

    @MainActor
    func testFormattedReplyCanShowItsQuotedHistoryAgain() async throws {
        let renderer = MailHTMLRenderer()
        let window = host(renderer, width: 420, height: 300, appearance: .aqua)
        defer { window.close() }
        var folded: Bool?
        renderer.quotedHistoryFound = { folded = $0 }
        let html = "<p>Thursday works.</p><blockquote type='cite'>Are you free next week?</blockquote>"
        for hide in [true, false] {
            try await renderer.display(html, hidesQuotedHistory: hide)
            XCTAssertEqual(folded, hide)
            try await eventually("formatted reply with requested quote visibility") {
                let text = try? await renderer.webView.evaluateJavaScript("document.body.innerText") as? String
                return text?.contains("Thursday works.") == true && text?.contains("Are you free next week?") == !hide
            }
        }
    }

    @MainActor
    func testFormattedMessageLoadsWithoutTrackingRequestOrScript() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "Loopback listener ready")
        let requested = expectation(description: "Mail resource requested")
        requested.isInverted = true
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { connection in requested.fulfill(); connection.cancel() }
        listener.start(queue: DispatchQueue(label: "Daymail.RenderTest"))
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port?.rawValue)
        let url = "http://127.0.0.1:\(port)/tracking"
        let renderer = MailHTMLRenderer()
        let input = """
            <html><body><p>Visible test message</p><img src="\(url)"><iframe src="\(url)"></iframe>
            <style>@import url(\(url));</style><script>window.executed = true;</script>
            <a href="\(url)" ping="\(url)">Read receipt</a></body></html>
            """
        try await renderer.display(input)
        let until = ContinuousClock.now.advanced(by: .seconds(10))
        var rendered = false
        while !rendered && ContinuousClock.now < until {
            rendered = (try? await renderer.webView.evaluateJavaScript(
                "document.body?.textContent?.includes('Visible test message') === true"
            )) as? Bool ?? false
            if !rendered { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertTrue(rendered)
        let inactive = try await renderer.webView.evaluateJavaScript(
            "window.executed === undefined && document.querySelectorAll('script,iframe,[ping]').length === 0 && document.querySelector('img')?.src.startsWith('daymail-image:') && !!document.querySelector('a[href]')"
        )
        XCTAssertEqual(inactive as? Bool, true)
        XCTAssertFalse(renderer.webView.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(renderer.webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        await fulfillment(of: [requested], timeout: 0.3)
    }
}

private final class FixtureImageProtocol: URLProtocol, @unchecked Sendable {
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAEElEQVR4nGNQmhkKRww4OQD2YwzBqPwapAAAAABJRU5ErkJggg==")!
    static let requests = Mutex<[URLRequest]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0.append(request) }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.png)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension MailHTMLTests {
    @MainActor
    func testEmbeddedImagesAndRemoteConsentInBothStyles() async throws {
        FixtureImageProtocol.requests.withLock { $0.removeAll() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureImageProtocol.self]
        let renderer = MailHTMLRenderer(imageConfiguration: config)
        let window = host(renderer, width: 420, height: 300, appearance: .aqua)
        defer { window.close() }
        var remoteFound = false
        renderer.remoteImagesFound = { remoteFound = $0 }
        let body = """
            <div style="background-image:url('https://images.example.invalid/paper.png')">
              <a href="https://studio.example.invalid/edition" target="_blank"><img alt="Edition" src="cid:hero%40studio"></a>
              <img alt="Poster" src="https://images.example.invalid/poster.png">
            </div>
            """
        let embedded = ["hero@studio": FixtureImageProtocol.png]
        for style in [MailVisualStyle.original, .reader] {
            try await renderer.display(body, style: style, inlineImages: embedded)
            XCTAssertTrue(remoteFound)
            try await eventually("embedded image ready and remote image withheld") {
                (try? await renderer.webView.evaluateJavaScript("""
                    document.images[0]?.naturalWidth === 4 && document.images[1]?.complete && document.images[1].naturalWidth === 0
                    """)) as? Bool == true
            }
        }
        XCTAssertEqual(FixtureImageProtocol.requests.withLock { $0.count }, 0)
        for style in [MailVisualStyle.original, .reader] {
            try await renderer.display(body, style: style, inlineImages: embedded, showsRemoteImages: true)
            try await eventually("both images visible") {
                (try? await renderer.webView.evaluateJavaScript(
                    "document.images.length === 2 && [...document.images].every(i => i.naturalWidth === 4)"
                )) as? Bool == true
            }
        }
        let requests = FixtureImageProtocol.requests.withLock { Array($0) }
        XCTAssertEqual(Set(requests.compactMap { $0.url?.lastPathComponent }), ["poster.png", "paper.png"])
        XCTAssertEqual(requests.filter { $0.url?.lastPathComponent == "poster.png" }.count, 1)
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil
                                            && $0.value(forHTTPHeaderField: "Referer") == nil })
        try await renderer.display("<p>Next message</p><img src='cid:hero%40studio'><img src='https://images.example.invalid/next.png'>")
        try await eventually("new message cannot reuse another message’s images") {
            (try? await renderer.webView.evaluateJavaScript("""
                document.body.innerText.includes('Next message') && document.images.length === 2 &&
                [...document.images].every(i => i.complete && i.naturalWidth === 0)
                """)) as? Bool == true
        }
        XCTAssertFalse(FixtureImageProtocol.requests.withLock { $0.contains { $0.url?.lastPathComponent == "next.png" } })
    }

    @MainActor
    func testLinkAndLinkedImageActivateWithoutNavigatingAway() async throws {
        let renderer = MailHTMLRenderer()
        let window = host(renderer, width: 480, height: 300, appearance: .aqua)
        defer { window.close() }
        var opened: [URL] = []
        renderer.openLink = { opened.append($0) }
        try await renderer.display("""
            <style>
                .edition { background-color: #204060; color: white; padding: 8px; }
                @media (max-width: 360px) { .edition { display: block; } }
            </style>
            <a class="edition" href="https://studio.example.invalid/edition" target="_blank"><img alt="Edition" src="cid:art">Edition</a>
            <a href="mailto:studio@example.invalid">Contact</a>
            """, inlineImages: ["art": FixtureImageProtocol.png])
        try await eventually("linked image") {
            (try? await renderer.webView.evaluateJavaScript("document.images[0]?.naturalWidth === 4")) as? Bool == true
        }
        let buttonColor = try await renderer.webView.evaluateJavaScript("getComputedStyle(document.links[0]).backgroundColor")
        XCTAssertEqual(buttonColor as? String, "rgb(32, 64, 96)")
        window.setContentSize(NSSize(width: 320, height: 300))
        try await eventually("sender’s narrow layout") {
            (try? await renderer.webView.evaluateJavaScript("getComputedStyle(document.links[0]).display")) as? String == "block"
        }
        try await assertFits(renderer)
        _ = try await renderer.webView.evaluateJavaScript("document.querySelector('img').click()")
        try await eventually("native link callback") { opened.count == 1 }
        XCTAssertEqual(opened.first?.absoluteString, "https://studio.example.invalid/edition")
        _ = try await renderer.webView.evaluateJavaScript("document.links[1].focus()")
        window.makeFirstResponder(renderer.webView)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            window.sendEvent(event)
        }
        try await eventually("keyboard activation") { opened.count == 2 }
        XCTAssertEqual(opened.last?.absoluteString, "mailto:studio@example.invalid")
        let current = try await renderer.webView.evaluateJavaScript("document.links.length")
        XCTAssertEqual(current as? Int, 2)
    }
}
