import Foundation
import SwiftMail

public extension RemoteMessage {
    /// A receiver's DMARC verdict authenticates the author domain of this delivery.
    func authenticatedSenderDomain(trusting services: Set<String>) -> String? {
        guard !services.isEmpty else { return nil }
        let fields = ListFields(raw)
        guard let from = fields.single("from"),
              case .mailbox(let author)? = AddressListEntry(from),
              let envelopeAuthor = EmailAddress(sender),
              author.address.caseInsensitiveCompare(envelopeAuthor.address) == .orderedSame,
              let at = author.address.lastIndex(of: "@") else { return nil }
        let domain = String(author.address[author.address.index(after: at)...]).lowercased()
        return fields.confirmsAuthorDomain(domain, trusting: services) ? domain : nil
    }
}

extension ListFields {
    fileprivate func confirmsAuthorDomain(_ domain: String, trusting services: Set<String>) -> Bool {
        let trusted = Set(services.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        guard !domain.isEmpty else { return false }
        var confirmed = false
        for value in fields["authentication-results"] ?? [] {
            guard let report = Self.withoutComments(value) else {
                // An unreadable report from this receiver could contain a conflicting verdict.
                let service = value.prefix { !$0.isWhitespace && $0 != ";" && $0 != "(" }
                if trusted.contains(service.lowercased()) { return false }
                continue
            }
            let clauses = report.components(separatedBy: ";")
            guard let service = clauses.first?.trimmingCharacters(in: .whitespaces).lowercased(),
                  !service.isEmpty, trusted.contains(service) else { continue }
            for clause in clauses.dropFirst() {
                let normalized = clause.lowercased().replacingOccurrences(of: #"[ \t]*=[ \t]*"#, with: "=",
                                                                          options: .regularExpression)
                let words = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
                guard let method = words.first, method.hasPrefix("dmarc=") || method.hasPrefix("dmarc/") else { continue }
                guard ["dmarc=pass", "dmarc/1=pass"].contains(method),
                      let properties = Self.parameters(Array(words.dropFirst())),
                      properties["header.from"] == domain else { return false }
                confirmed = true
            }
        }
        return confirmed
    }

    /// Associate a receiver's DKIM result with exactly one signature, including the case-sensitive
    /// header.b identity. An unrelated passing signature in the same message proves nothing.
    func verifiedListSignature(trusting services: Set<String>) -> Bool {
        let trusted = Set(services.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        guard !trusted.isEmpty, let rawSignatures = fields["dkim-signature"], !rawSignatures.isEmpty else { return false }
        let signatures = rawSignatures.map { Self.parameters($0.split(separator: ";").map(String.init)) }
        guard signatures.allSatisfy({ $0 != nil }) else { return false }
        for raw in fields["authentication-results"] ?? [] {
            guard let report = Self.withoutComments(raw) else { continue }
            let clauses = report.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let service = clauses.first, trusted.contains(service.lowercased()) else { continue }
            for clause in clauses.dropFirst() {
                let words = clause.split(whereSeparator: \.isWhitespace).map(String.init)
                guard words.first?.lowercased() == "dkim=pass", let params = Self.parameters(Array(words.dropFirst())),
                      let prefix = params["header.b"], prefix.utf8.count >= 8,
                      UnsubscribeParser.matches(prefix, #"\A[A-Za-z0-9+/=]+\z"#) else { continue }
                let candidates = signatures.compactMap { $0 }.filter { signature in
                    signature["b"]?.filter({ !$0.isWhitespace }).hasPrefix(prefix) == true
                }
                guard candidates.count == 1, let signature = candidates.first, let d = signature["d"]?.lowercased(),
                      let h = signature["h"] else { continue }
                if let signer = params["header.d"] {
                    guard signer.lowercased() == d else { continue }
                } else {
                    guard let identity = params["header.i"], identity.lowercased() == (signature["i"] ?? "@" + d).lowercased() else { continue }
                }
                if let selector = params["header.s"], selector.lowercased() != signature["s"]?.lowercased() { continue }
                let signed = Set(h.lowercased().split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) })
                if signed.isSuperset(of: ["from", "list-unsubscribe", "list-unsubscribe-post"]) { return true }
            }
        }
        return false
    }

    private static func parameters(_ fields: [String]) -> [String: String]? {
        var result: [String: String] = [:]
        for field in fields {
            guard let split = field.firstIndex(of: "=") else { return nil }
            let key = field[..<split].trimmingCharacters(in: .whitespaces).lowercased()
            let value = field[field.index(after: split)...].trimmingCharacters(in: .whitespaces)
            guard result[key] == nil, !key.isEmpty else { return nil }
            result[key] = value
        }
        return result
    }

    /// Parenthesized diagnostic prose is never authentication evidence. Decline quoted or malformed
    /// reports to avoid interpreting a quoted semicolon or a nested comment as an additional result.
    private static func withoutComments(_ input: String) -> String? {
        var depth = 0, escaped = false, output = ""
        for ch in input {
            if escaped { escaped = false; continue }
            if depth > 0 && ch == "\\" { escaped = true; continue }
            if ch == "(" { depth += 1; output.append(" "); continue }
            if ch == ")" { guard depth > 0 else { return nil }; depth -= 1; continue }
            if depth == 0 {
                guard ch != "\"" && ch != "\\" else { return nil }
                output.append(ch)
            }
        }
        return depth == 0 ? output : nil
    }
}
