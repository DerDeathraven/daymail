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
    static func plainText(from html: String) -> String {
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
