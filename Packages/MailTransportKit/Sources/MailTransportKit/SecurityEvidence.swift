import Foundation
import SwiftMail

public extension RemoteMessage {
    /// Old IMAP caches stored just the address. Recover the display claim from the
    /// original headers only when it belongs to that same mailbox.
    var senderForTriage: String {
        guard let mailbox = EmailAddress(sender) else { return sender }
        var display = mailbox.name
        if display == nil, let raw {
            let prefix = raw.prefix(128 * 1024)
            let ends = [Data([10, 10]), Data([10, 13, 10])].compactMap { prefix.range(of: $0)?.upperBound }
            if let end = ends.min(), let parsed = try? EMLParser.parse(Data(prefix[..<end])),
               let author = parsed.header.fromAddresses.mailboxes.first,
               author.address.caseInsensitiveCompare(mailbox.address) == .orderedSame {
                display = author.name
            }
        }
        guard let display, !display.isEmpty else { return mailbox.address }
        return "\(display) <\(mailbox.address)>"
    }

    /// Local evidence only. The AI privacy boundary reduces these hostnames to
    /// eligible public registrable domains before any cloud request.
    var linkHosts: [String] {
        guard let htmlBody else { return [] }
        return SecurityEvidence.linkHosts(in: htmlBody)
    }

    var securitySignals: [String] { securitySignals(trustingAuthenticationServices: []) }

    /// Indicates a mailing-list envelope for topic tagging. It grants no trust to the sender.
    var hasMailingListHeaders: Bool {
        guard let raw, let headers = SecurityEvidence.unfoldedHeaders(raw) else { return false }
        for line in headers.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...]
            switch line[..<colon].lowercased() {
            case "list-id":
                if value.range(of: #"<[^<>\s@]+\.[^<>\s@]+>"#, options: .regularExpression) != nil { return true }
            case "list-unsubscribe":
                if value.range(of: #"<(?:https?://|mailto:)[^<>\s]+>"#,
                               options: [.regularExpression, .caseInsensitive]) != nil { return true }
            default: continue
            }
        }
        return false
    }

    /// Pass an authserv-id only for a receiving service known to remove forged
    /// results for that identifier before delivery (RFC 8601, section 5).
    /// The empty default never promotes a sender-supplied result to trusted.
    func securitySignals(trustingAuthenticationServices services: Set<String>) -> [String] {
        var signals = Set<String>()
        func domain(_ mailbox: String) -> String? {
            EmailAddress(mailbox)?.address.split(separator: "@").last.map { $0.lowercased() }
        }
        if let source = domain(sender), replyTo.compactMap(domain).contains(where: { $0 != source }) {
            signals.insert("reply-to:mismatch")
        }
        if let raw, !services.isEmpty {
            signals.formUnion(SecurityEvidence.results(raw, trustedServices: services))
        }
        if let htmlBody {
            if SecurityEvidence.hasMisleadingLink(htmlBody) { signals.insert("link:mismatch") }
            if SecurityEvidence.hasPlaceholderFooter(htmlBody) { signals.insert("footer:placeholders") }
        }
        return signals.sorted()
    }
}

enum SecurityEvidence {
    /// Only report the contrast between a web link and destinationless footer controls.
    /// A named fragment, relative path or mailto link may be intentional. Never follow it.
    static func hasPlaceholderFooter(_ html: String) -> Bool {
        guard html.utf8.count <= 256 * 1024,
              html.range(of: "abmelden", options: .caseInsensitive) != nil
                || html.range(of: "unsubscribe", options: .caseInsensitive) != nil,
              let document = try? XMLDocument(data: Data(html.utf8),
                                              options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
              let nodes = try? document.nodes(forXPath: """
                (//body//a | //body//text()[normalize-space() and not(ancestor::a)])
                  [not(ancestor::blockquote or ancestor::del or ancestor::script or ancestor::style or ancestor-or-self::*[@hidden])]
                """), nodes.count <= 4096 else { return false }
        var unsubscribe = false, legal = false, webLink = false
        let separators = CharacterSet(charactersIn: "|·•–—-,").union(.newlines)
        for node in nodes {
            // Tidy percent-encodes leading spaces in an href such as " # ".
            let href = (node as? XMLElement)?.attribute(forName: "href")?.stringValue?
                .replacingOccurrences(of: "%20", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let placeholder = href.isEmpty || href == "#"
            if !placeholder, let url = URLComponents(string: href),
               ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false {
                webLink = true
            }
            guard let text = node.stringValue, text.utf8.count <= 160 else { continue }
            for label in text.lowercased().components(separatedBy: separators) {
                switch label.trimmingCharacters(in: .whitespacesAndNewlines) {
                case "unsubscribe", "abmelden":
                    // A second copy of a label outside a working control is ambiguous.
                    guard placeholder else { return false }
                    unsubscribe = true
                case "impressum", "datenschutz", "datenschutzerklärung", "privacy", "privacy policy", "legal notice":
                    guard placeholder else { return false }
                    legal = true
                default: break
                }
            }
        }
        return webLink && unsubscribe && legal
    }

    static func unfoldedHeaders(_ raw: Data) -> String? {
        let prefix = raw.prefix(256 * 1024)
        let boundaries = ["\r\n\r\n", "\n\n"].compactMap { prefix.range(of: Data($0.utf8))?.lowerBound }
        guard let end = boundaries.min() else { return nil }
        return String(decoding: prefix[..<end], as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: #"\n[ \t]+"#, with: " ", options: .regularExpression)
    }

    static func results(_ raw: Data, trustedServices: Set<String>) -> Set<String> {
        let trusted = Set(trustedServices.map { $0.lowercased() })
        guard let block = unfoldedHeaders(raw) else { return [] }
        var signals = Set<String>()
        for line in block.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "authentication-results" else { continue }
            let parts = line[line.index(after: colon)...].lowercased().split(separator: ";")
            guard let service = parts.first?.trimmingCharacters(in: .whitespaces), trusted.contains(service) else { continue }
            for part in parts.dropFirst() {
                let first = part.trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace).first
                switch first {
                case "dmarc=pass": signals.insert("dmarc:pass")
                case "dmarc=fail": signals.insert("dmarc:fail")
                case "dkim=pass": signals.insert("dkim:pass")
                case "dkim=fail": signals.insert("dkim:fail")
                case "spf=pass": signals.insert("spf:pass")
                case "spf=fail": signals.insert("spf:fail")
                default: continue
                }
            }
        }
        return signals
    }

    static func linkHosts(in html: String) -> [String] {
        let sample = String(html.prefix(256 * 1024))
        let regex = #/<a\b[^<>]{0,2048}?\s+href\s*=\s*(?:"([^"]{1,2048})"|'([^']{1,2048})'|([^\s"'<>]{1,2048}))/#
        var hosts = Set<String>()
        // Regex matching is bounded to a single tag. Only host fields escape this method.
        for match in sample.matches(of: regex.ignoresCase()) {
            guard let field = match.1 ?? match.2 ?? match.3,
                  let url = URLComponents(string: String(field)),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil, let value = url.host else { continue }
            let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let labels = host.split(separator: ".")
            guard labels.count >= 2, !host.contains(":"), !host.contains("%"),
                  !["local", "internal", "localhost", "lan", "home", "invalid"].contains(labels.last.map(String.init) ?? ""),
                  !host.allSatisfy({ $0.isNumber || $0 == "." }) else { continue }
            hosts.insert(host)
            if hosts.count == 64 { break }
        }
        return hosts.sorted()
    }

    /// A positive hint only. Absence of a detectable mismatch is not evidence
    /// that a link is safe. Comparison happens offline and URLs are never opened.
    static func hasMisleadingLink(_ html: String) -> Bool {
        let sample = String(html.prefix(256 * 1024))
        let pattern = #"<a\b[^>]{0,2048}?\bhref\s*=\s*["'](https?://[^"'\s>]{1,2048})["'][^>]{0,1024}>\s*(https?://[^<\s]{1,2048})\s*</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        let string = sample as NSString
        return regex.matches(in: sample, range: NSRange(location: 0, length: string.length)).contains { match in
            guard let first = URL(string: string.substring(with: match.range(at: 1)))?.host,
                  let second = URL(string: string.substring(with: match.range(at: 2)))?.host else { return false }
            return first.caseInsensitiveCompare(second) != .orderedSame
        }
    }
}
