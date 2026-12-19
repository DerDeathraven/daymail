import Foundation
import SwiftMail

public enum MessageCodec {
    public static let maximumMessageBytes = 32 * 1_024 * 1_024

    /// Parses an exported .eml with the same MIME path used by live IMAP fetches.
    public static func parse(_ raw: Data, uid: UInt32 = 0) throws -> RemoteMessage {
        guard raw.count <= maximumMessageBytes else { throw MailTransportError.oversizedMessage }
        let message = try EMLParser.parse(raw)
        var record = metadata(message.header, uid: uid)
        // A standalone MIME file has no authoritative IMAP flags.
        record.isDraft = nil
        record.raw = raw
        record.htmlBody = message.htmlBody
        record.text = message.textBody ?? plainText(from: message.htmlBody ?? "")
        record.attachments = message.attachments.compactMap { part in
            guard let data = part.decodedData() else { return nil }
            let name = safeFileName(part.filename ?? "Attachment")
            return MailFile(name: name, mimeType: part.contentType, data: data)
        }
        if record.attachments.count < message.attachments.count {
            record.bodyIssue = "One or more attachments could not be decoded."
        }
        return record
    }

    /// Resolve embedded resources from the original MIME, including messages cached by older clients.
    /// The caller validates raster bytes before display. Content-ID matching is case sensitive.
    public static func inlineImages(in record: RemoteMessage) -> [String: Data] {
        // An HTML entity or CSS escape can also spell part of a CID reference.
        guard let html = record.htmlBody,
              html.range(of: "cid:", options: .caseInsensitive) != nil || html.contains("&#")
                  || html.contains("&colon;") || html.contains("\\"),
              let raw = record.raw,
              raw.count <= maximumMessageBytes, let message = try? EMLParser.parse(raw) else { return [:] }
        var images = [String: Data]()
        var remaining = 16 * 1_024 * 1_024
        // SwiftMail scopes cids to the outer message, excluding nested forwarded messages.
        for part in message.cids {
            guard images.count < 128, remaining > 0 else { break }
            guard part.contentType.lowercased().hasPrefix("image/"),
                  let id = part.contentId, !id.isEmpty, id.utf8.count <= 998, !id.containsControl,
                  images[id] == nil, let bytes = part.decodedData(), !bytes.isEmpty,
                  bytes.count <= remaining else { continue }
            images[id] = bytes
            remaining -= bytes.count
        }
        return images
    }

    static func safeFileName(_ value: String) -> String {
        let leaf = value.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        let cleaned = leaf.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "Attachment" : String(cleaned.prefix(180))
    }

    static func metadata(_ info: MessageInfo, uid: UInt32) -> RemoteMessage {
        var references = (info.references ?? []).map(\.description)
        if let parent = info.inReplyTo?.description, references.last != parent { references.append(parent) }
        return RemoteMessage(uid: uid, subject: info.subject ?? "", sender: info.fromAddresses.mailboxes.first?.description ?? "",
                             to: info.toAddresses.mailboxes.map(\.address), cc: info.ccAddresses.mailboxes.map(\.address),
                             bcc: info.bccAddresses.mailboxes.map(\.address), replyTo: info.replyToAddresses.mailboxes.map(\.address), date: info.date ?? info.internalDate ?? Date(timeIntervalSince1970: 0),
                             messageID: info.messageId?.description, references: references,
                             text: "", raw: nil, attachments: [], isRead: info.flags.contains(.seen),
                             isFlagged: info.flags.contains(.flagged), isDraft: info.flags.contains(.draft), bodyIssue: nil)
    }

    /// Convert markup to readable text without instantiating a renderer or loading URLs.
    public static func plainText(from html: String) -> String {
        html
            .replacingOccurrences(of: #"(?is)<(script|style|head)\b[^>]*>.*?</\1\s*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)</?(?:br|p|div|li|tr|h[1-6])\b[^>]*>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension OutgoingMessage {
    public var messageID: String {
        let domain = EmailAddress(from)?.address.split(separator: "@").last.map(String.init) ?? "localhost"
        return MessageID(localPart: id.uuidString.lowercased(), domain: domain).description
    }

    func asEmail() throws -> Email {
        func mailbox(_ field: String) throws -> EmailAddress {
            guard !field.containsControl, let value = EmailAddress(field), value.address.contains("@") else {
                throw MailTransportError.invalidAddress
            }
            return value
        }
        guard !subject.containsControl else { throw MailTransportError.invalidHeader }
        let files = try attachments.map { file in
            guard !file.name.containsControl,
                  file.mimeType.range(of: #"^[a-zA-Z0-9!#$&^_.+-]+/[a-zA-Z0-9!#$&^_.+-]+$"#, options: .regularExpression) != nil
            else { throw MailTransportError.invalidHeader }
            return Attachment(filename: MessageCodec.safeFileName(file.name), mimeType: file.mimeType, data: file.data)
        }
        var result = try Email(sender: mailbox(from), recipients: to.map(mailbox), ccRecipients: cc.map(mailbox),
                               bccRecipients: bcc.map(mailbox), subject: subject, textBody: text, attachments: files)
        result.messageID = MessageID(messageID)
        func reference(_ id: String) throws -> String {
            guard id.range(of: #"^<?[^<>\s@]+@[^<>\s@]+>?$"#, options: .regularExpression) != nil,
                  !id.containsControl, let parsed = MessageID(id) else { throw MailTransportError.invalidHeader }
            return parsed.description
        }
        var fields: [String: String] = [:]
        if let inReplyTo { fields["In-Reply-To"] = try reference(inReplyTo) }
        if !references.isEmpty { fields["References"] = try references.map(reference).joined(separator: " ") }
        result.additionalHeaders = fields
        return result
    }
}

extension String {
    var containsControl: Bool { unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
}
