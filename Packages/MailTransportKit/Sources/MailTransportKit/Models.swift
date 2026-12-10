import Foundation
import SwiftMail

/// Parse complete recipient fields using the same address grammar as the transports.
public func mailRecipientAddresses(_ fields: [String]) -> [String] {
    fields.flatMap { field in
        // The composer also accepts semicolons between recipients. Preserve RFC group syntax.
        let list = field.contains(":") ? field : field.replacingOccurrences(of: ";", with: ",")
        return AddressParser.parseAddressList(list).mailboxes.map(\.address)
    }
}

public struct MailEndpoint: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var startTLS: Bool
    public init(host: String, port: Int, startTLS: Bool = false) {
        self.host = host
        self.port = port
        self.startTLS = startTLS
    }
}

public struct TransportAccount: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var address: String
    public var username: String
    public var imap: MailEndpoint
    public var smtp: MailEndpoint
    public init(id: UUID, address: String, username: String, imap: MailEndpoint, smtp: MailEndpoint) {
        self.id = id
        self.address = address
        self.username = username
        self.imap = imap
        self.smtp = smtp
    }
}

public struct RemoteFolder: Codable, Hashable, Sendable {
    public let name: String
    public let role: String?
    public init(name: String, role: String?) { self.name = name; self.role = role }
}

public struct FolderInventory: Codable, Sendable {
    public let uidValidity: UInt32
    public let uids: [UInt32]
    public init(uidValidity: UInt32, uids: [UInt32]) { self.uidValidity = uidValidity; self.uids = uids }
}

public struct RemoteLocation: Codable, Hashable, Sendable {
    public let folder: String
    public let uidValidity: UInt32
    public let uid: UInt32
    public init(folder: String, uidValidity: UInt32, uid: UInt32) {
        self.folder = folder
        self.uidValidity = uidValidity
        self.uid = uid
    }
}

public struct MailFile: Codable, Hashable, Sendable {
    public let name: String
    public let mimeType: String
    public let data: Data
    public init(name: String, mimeType: String, data: Data) {
        self.name = name
        self.mimeType = mimeType
        self.data = data
    }
}

public struct RemoteMessage: Codable, Sendable {
    public var uid: UInt32
    public var subject: String
    public var sender: String
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]? = nil
    public var replyTo: [String]
    public var date: Date
    public var messageID: String?
    public var references: [String]
    public var text: String
    public var htmlBody: String? = nil
    public var raw: Data?
    public var attachments: [MailFile]
    public var isRead: Bool
    public var isFlagged: Bool
    public var isDraft: Bool? = nil
    /// A bounded download or parse failure means body/attachment evidence is incomplete.
    public var bodyIssue: String?

    public init(uid: UInt32, subject: String, sender: String, to: [String] = [], cc: [String] = [],
                bcc: [String]? = nil, replyTo: [String] = [], date: Date, messageID: String? = nil,
                references: [String] = [], text: String = "", htmlBody: String? = nil, raw: Data? = nil,
                attachments: [MailFile] = [], isRead: Bool = false, isFlagged: Bool = false,
                isDraft: Bool? = nil, bodyIssue: String? = nil) {
        self.uid = uid
        self.subject = subject
        self.sender = sender
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.replyTo = replyTo
        self.date = date
        self.messageID = messageID
        self.references = references
        self.text = text
        self.htmlBody = htmlBody
        self.raw = raw
        self.attachments = attachments
        self.isRead = isRead
        self.isFlagged = isFlagged
        self.isDraft = isDraft
        self.bodyIssue = bodyIssue
    }
}

public struct OutgoingMessage: Codable, Sendable {
    public var id: UUID
    public var from: String
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var text: String
    public var attachments: [MailFile]
    public var inReplyTo: String?
    public var references: [String]
    public var appleMailReplyTarget: AppleMailReplyTarget?
    public init(id: UUID, from: String, to: [String], cc: [String] = [], bcc: [String] = [], subject: String, text: String, attachments: [MailFile] = [], inReplyTo: String? = nil, references: [String] = []) {
        self.id = id
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.text = text
        self.attachments = attachments
        self.inReplyTo = inReplyTo
        self.references = references
    }
}

public struct SubmissionReceipt: Sendable {
    public let messageID: String
    public init(messageID: String) { self.messageID = messageID }
}

public enum MailSubmissionError: Error, LocalizedError {
    case uncertain, rejected, temporary
    public var errorDescription: String? {
        switch self {
        case .uncertain: "The server may have accepted this message. Check Sent and delivery before retrying."
        case .rejected: "The server rejected this message. Review the addresses and message before sending again."
        case .temporary: "The server did not accept the message. It can be retried."
        }
    }
}

public enum MailTransportError: Error, LocalizedError {
    case missingPassword, authenticationFailed, keychain(Int32), invalidEndpoint, invalidHeader, invalidAddress
    case staleMailbox, missingMessage, unsafeMove, oversizedMessage, invalidMailbox, ambiguousMove
    public var errorDescription: String? {
        switch self {
        case .missingPassword: "Enter the account password in Settings."
        case .authenticationFailed: "The sending server rejected the account credentials. Update the username or app password in Settings."
        case .keychain(let status): "Keychain returned status \(status)."
        case .invalidEndpoint: "Enter a mail server hostname and a port between 1 and 65535."
        case .invalidHeader: "The message contains an invalid header or attachment name."
        case .invalidAddress: "Enter a valid sender and recipient address."
        case .staleMailbox: "The mailbox identity changed. Synchronize before trying again."
        case .missingMessage: "This message is no longer in the selected mailbox."
        case .unsafeMove: "This server cannot move a message safely."
        case .oversizedMessage: "The message exceeds the download size limit."
        case .invalidMailbox: "The mailbox name is invalid."
        case .ambiguousMove: "The server may already have moved this message. Synchronize both folders before retrying."
        }
    }
}
