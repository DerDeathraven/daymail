import Foundation
import Testing
@testable import MailTransportKit

@Suite struct UnsubscribeTests {
    private func mail(_ headers: [String] = [], subject: String = "Dispatch", text: String = "News", html: String? = nil) -> RemoteMessage {
        let raw = Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + text).utf8)
        return RemoteMessage(uid: 9, subject: subject, sender: "digest@company.example", date: .now,
                             text: text, htmlBody: html, raw: raw)
    }

    @Test func parseRealFoldedHeadersAndPreserveOpaqueValues() {
        let message = mail(["List-Id: News <WEEKLY.Company.Example>",
                            "List-Unsubscribe: <mailto:leave+Token@lists.example?subject=Unsubscribe%20Ax%2FB&body=a%0D%0Ab>,",
                            " <https://lists.example/o?t=Token%2Bx>"], text: "List-Id: <body.other.example>")
        let options = message.unsubscribeOptions
        #expect(options.listID == "weekly.company.example")
        #expect(options.mail?.address == "leave+Token@lists.example")
        #expect(options.mail?.subject == "Unsubscribe Ax/B")
        #expect(options.mail?.body == "a\r\nb")
        #expect(options.webURL?.absoluteString == "https://lists.example/o?t=Token%2Bx")
        #expect(mail(text: "List-Unsubscribe: <mailto:stolen@example.org>").unsubscribeOptions.mail == nil)
    }

    @Test func profileAuthenticatesOnlyTheSelectedMessagesAuthorDomain() {
        let author = "From: Dispatch <digest@company.example>"
        let pass = "Authentication-Results: mx.example; dmarc=pass (p=reject)\r\n header.from=company.example"
        let fail = "Authentication-Results: mx.example; dmarc=fail header.from=company.example"
        func domain(_ headers: [String]) -> String? {
            mail(headers).authenticatedSenderDomain(trusting: ["MX.example"])
        }
        #expect(domain([author, pass]) == "company.example")
        #expect(mail([author, pass]).authenticatedSenderDomain(trusting: []) == nil)
        #expect(domain([author, pass.replacingOccurrences(of: "mx.example", with: "foreign.example")]) == nil)
        #expect(domain([author, pass.replacingOccurrences(of: "header.from=company", with: "header.from=other")]) == nil)
        #expect(domain([author, "Authentication-Results: mx.example; dkim=pass header.d=company.example"]) == nil)
        #expect(domain([author, pass, fail]) == nil)
        #expect(domain([author, pass, fail.replacingOccurrences(of: "dmarc=fail", with: "dmarc = fail")]) == nil)
        #expect(domain([author, pass, fail.replacingOccurrences(of: "dmarc=fail", with: "dmarc/1=fail")]) == nil)
        #expect(domain([author, author, pass]) == nil)
        #expect(domain([author + ", impostor@other.example", pass]) == nil)
        #expect(domain(["From: impostor@company.example", pass]) == nil)
        #expect(domain([author, "Authentication-Results: mx.example; spf=pass (dmarc=pass header.from=company.example)"]) == nil)
    }

    @Test(arguments: ["mailto:a@example.com,b@example.com", "mailto:a@example.com%2Cb@example.com",
                      "mailto:a@example.com?bcc=x@example.com", "mailto:a@example.com?body=%00bad",
                      "mailto:a@example.com?subject=foo%0D%0ABcc%3Ax@example.com", "mailto:a@example.com?subject=a&subject=b"])
    func rejectsExtraRecipientsAndInjectedHeaders(_ url: String) {
        #expect(mail(["List-Unsubscribe: <\(url)>"]).unsubscribeOptions.mail == nil)
    }

    @Test func extractsLabeledLinksAndIgnoresQuotes() {
        let html = """
        <p>News <a href="https://news.example/read">Read</a></p>
        <blockquote><a href="https://other.example/x">Unsubscribe</a></blockquote>
        <a href="https://lists.example/preferences">Manage preferences</a>
        <a href="https://lists.example/x?a=Beta&amp;b=2"><span>Newsletter abbestellen</span></a>
        """
        #expect(mail(html: html).unsubscribeOptions.webURL?.absoluteString == "https://lists.example/x?a=Beta&b=2")
        #expect(mail(text: "Read more <https://news.example/read>\n\nUnsubscribe:\nhttps://lists.example/token").unsubscribeOptions.webURL?.path == "/token")
        #expect(mail(text: "Unsubscribe\nhttps://lists.example/token").unsubscribeOptions.webURL?.path == "/token")
        #expect(mail(text: "Fine\n> Unsubscribe: https://lists.example/x").unsubscribeOptions.webURL == nil)
        #expect(mail(html: "<a href='mailto:leave@lists.example'>Unsubscribe</a>").unsubscribeOptions.mail?.address == "leave@lists.example")
    }

    private let list = ["List-Unsubscribe: <https://lists.example/one-click>", "List-Unsubscribe-Post: List-Unsubscribe=One-Click"]
    private let signature = "DKIM-Signature: v=1; d=company.example; s=dispatch; b=ABCDEFGHone; h=From:List-Unsubscribe:List-Unsubscribe-Post"
    private let proof = "Authentication-Results: mx.example; dkim=pass header.d=company.example header.s=dispatch header.b=ABCDEFGH"
    @Test func headerRoutesPrecedeFootersAndPostURLNeverBecomesBrowserFallback() {
        let body = "<a href='mailto:footer@company.example'>Unsubscribe</a>"
        let ordinary = mail([list[0]], html: body).unsubscribeOptions
        #expect(ordinary.mail == nil && ordinary.webURL?.path == "/one-click")
        #expect(mail(list).unsubscribeOptions.webURL == nil)
        #expect(mail(list, html: "<a href='https://lists.example/one-click'>Unsubscribe</a>").unsubscribeOptions.webURL?.path == "/one-click")
        let separate = mail(list, html: body + "<a href='https://lists.example/preferences'>Manage preferences</a>").unsubscribeOptions
        #expect(separate.headerMail == nil && separate.mail?.address == "footer@company.example")
        #expect(separate.webURL?.path == "/preferences")
    }

    @Test func requiresEvidenceForTheSpecificSignatureAndBothHeaders() {
        func eligible(_ headers: [String]) -> Bool {
            mail(list + headers).verifiedOneClickURL(trustingAuthenticationServices: ["mx.example"]) != nil
        }
        #expect(eligible([signature, proof]))
        #expect(!eligible([signature, proof.replacingOccurrences(of: "mx.example", with: "rogue.example")]))
        #expect(!eligible([signature, proof.replacingOccurrences(of: "dkim=pass", with: "dkim=fail")]))
        #expect(!eligible([signature, proof.replacingOccurrences(of: "ABCDEFGH", with: "abcdefgh")]))
        #expect(!eligible([signature, proof.replacingOccurrences(of: "company.example", with: "other.example")]))
        #expect(!eligible([signature.replacingOccurrences(of: ":List-Unsubscribe-Post", with: ""), proof]))
        #expect(!eligible([signature, signature.replacingOccurrences(of: "one", with: "two"), proof]))
        #expect(!eligible([signature, proof, list[0]]))
        #expect(!eligible([signature, "Authentication-Results: mx.example; spf=fail (bad; dkim=pass header.d=company.example header.b=ABCDEFGH)"]))
        #expect(mail(list + [signature, proof]).verifiedOneClickURL(trustingAuthenticationServices: []) == nil)
    }

    @Test func distinguishesCompletionFromARequiredStep() {
        #expect(mail(subject: "You have been unsubscribed").unsubscribeConfirmation.confirmed)
        let confirmation = mail(subject: "Confirm your unsubscribe", text: "Confirm: https://lists.example/abc").unsubscribeConfirmation
        #expect(confirmation.isRequest && !confirmation.confirmed)
        #expect(confirmation.link?.path == "/abc")
        #expect(mail(text: "Click here if you want to unsubscribe").unsubscribeConfirmation.confirmed == false)
        #expect(mail(text: "\n> You have been unsubscribed").unsubscribeConfirmation.confirmed == false)
        #expect(!mail(text: "You are unsubscribed if you click here.").unsubscribeConfirmation.confirmed)
        #expect(!mail(subject: "You have been unsubscribed?").unsubscribeConfirmation.confirmed)
    }

    @Test func enforcesPublicHTTPSAndPinsTheConnection() {
        for endpoint in ["http://news.example/path", "file:///tmp/x", "https://user@news.example/path", "https://news.example:8443/path",
                         "https://127.0.0.1/", "https://[::1]/", "https://printer.local/path", "https://name.home.arpa/path"] {
            #expect(UnsubscribeParser.web(endpoint) == nil)
        }
        for ip in ["0.0.0.0", "10.3.4.5", "100.64.0.1", "127.0.0.1", "169.254.169.254", "172.16.0.1", "192.168.10.1", "192.0.2.1", "224.0.0.1",
                   "::1", "::ffff:127.0.0.1", "fd00::1", "fe80::1", "2001:db8::1", "64:ff9b::a00:1", "2002:7f00:1::1"] {
            #expect(!OneClickUnsubscribe.isPublicAddress(ip))
        }
        #expect(OneClickUnsubscribe.isPublicAddress("8.8.8.8"))
        #expect(OneClickUnsubscribe.isPublicAddress("2606:4700:4700::1111"))
        let args = OneClickUnsubscribe.arguments(host: "news.example", address: "8.8.8.8")
        #expect(args.first == "--disable" && args.contains("news.example:443:8.8.8.8"))
        #expect(!args.contains("--location") && args.contains("List-Unsubscribe=One-Click"))
        #expect(args.suffix(2) == ["--config", "-"])
    }
}
