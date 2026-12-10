import CryptoKit
import Foundation

private struct MailReply<Value: Decodable>: Decodable {
    let ok: Bool
    let code: String?
    let value: Value?
    enum CodingKeys: String, CodingKey { case ok, code, value }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        code = try c.decodeIfPresent(String.self, forKey: .code)
        guard !ok || c.contains(.value) else { throw AppleMailAutomationError.invalidResponse }
        value = try c.decodeIfPresent(Value.self, forKey: .value)
    }
}

private struct MailRow: Decodable {
    let uid: UInt32
    let subject, sender: String
    let timestamp: Double
    let messageID: String?
    let references: [String]?
    let read, flagged: Bool
    let to, cc, bcc: [String]?
    let replyTo: [String]?
    let source, content, bodyIssue: String?

    func message(includeBody: Bool) -> RemoteMessage {
        let date = Date(timeIntervalSince1970: timestamp)
        let identity = AppleMailMessageIdentity(messageID: messageID, subject: subject, sender: sender, date: date)
        var record = RemoteMessage(uid: uid, subject: subject, sender: sender, to: to ?? [], cc: cc ?? [],
                                   bcc: bcc, replyTo: replyTo ?? [], date: date,
                                   messageID: identity.messageID.map { "<" + $0 + ">" },
                                   references: references ?? [], isRead: read, isFlagged: flagged)
        guard includeBody else { return record }
        record.text = content ?? ""
        guard let source, !source.isEmpty, source.utf8.count <= MessageCodec.maximumMessageBytes else {
            record.bodyIssue = "Apple Mail has an incomplete or oversized copy of this message."
            return record
        }
        let raw = Data(source.utf8)
        do {
            let decoded = try MessageCodec.parse(raw, uid: uid)
            let rawID = AppleMailMessageIdentity(messageID: decoded.messageID, subject: subject,
                                                 sender: sender, date: date).messageID
            guard identity.messageID == nil || rawID == identity.messageID else {
                record.bodyIssue = "Apple Mail’s source and envelope identify different messages."
                return record
            }
            record.raw = raw
            record.text = decoded.text
            record.htmlBody = decoded.htmlBody
            record.attachments = decoded.attachments
            record.references = decoded.references
            record.to = decoded.to.isEmpty ? record.to : decoded.to
            record.cc = decoded.cc.isEmpty ? record.cc : decoded.cc
            record.bcc = decoded.bcc?.isEmpty == false ? decoded.bcc : record.bcc
            record.replyTo = decoded.replyTo.isEmpty ? record.replyTo : decoded.replyTo
            record.bodyIssue = bodyIssue == nil ? decoded.bodyIssue : "Apple Mail reported incomplete message content."
        } catch {
            record.bodyIssue = "Apple Mail’s message source could not be decoded."
        }
        return record
    }
}

public actor AppleMailTransport: IdentityCheckedMailTransport {
    private let accountID, address: String
    private let execute: AppleMailExecutor

    public init(accountID: String, address: String) {
        self.init(accountID: accountID, address: address, execute: AppleMailScript.run)
    }
    init(accountID: String, address: String, execute: @escaping AppleMailExecutor) {
        self.accountID = accountID
        self.address = address
        self.execute = execute
    }

    public static func discoverAccounts() async throws -> [AppleMailAccount] {
        try await discoverAccounts(using: AppleMailScript.run)
    }
    static func discoverAccounts(using execute: AppleMailExecutor) async throws -> [AppleMailAccount] {
        let request = AppleMailRequest(op: "accounts")
        let accounts: [AppleMailAccount] = try await required(request, using: execute)
        guard Set(accounts.map(\.id)).count == accounts.count,
              accounts.allSatisfy({ !$0.id.isEmpty && !$0.addresses.isEmpty }) else {
            throw AppleMailAutomationError.invalidResponse
        }
        return accounts
    }

    private static func call<Value: Decodable>(_ request: AppleMailRequest, using execute: AppleMailExecutor,
                                               as: Value.Type) async throws -> Value? {
        let reply: MailReply<Value>
        do {
            let bytes = try await execute(request)
            reply = try JSONDecoder().decode(MailReply<Value>.self, from: bytes)
        } catch {
            // If we lost the script's reply, it may already have handed off the mail or move.
            if request.op == "send" { throw MailSubmissionError.uncertain }
            if request.op == "move" { throw MailTransportError.ambiguousMove }
            if let error = error as? AppleMailAutomationError { throw error }
            if error is CancellationError { throw CancellationError() }
            throw AppleMailAutomationError.invalidResponse
        }
        guard reply.ok else {
            if request.op == "send" {
                switch reply.code {
                case "uncertain": throw MailSubmissionError.uncertain
                case "unavailable", "temporary": throw MailSubmissionError.temporary
                case "denied": throw AppleMailAutomationError.permissionDenied
                case "account": throw AppleMailAutomationError.accountUnavailable
                case "missing": throw MailTransportError.missingMessage
                case "stale", "mailbox": throw MailTransportError.staleMailbox
                case "invalid", "unsupported", "size", "rejected": throw MailSubmissionError.rejected
                default: throw MailSubmissionError.uncertain
                }
            }
            switch reply.code {
            case "denied": throw AppleMailAutomationError.permissionDenied
            case "account": throw AppleMailAutomationError.accountUnavailable
            case "mailbox": throw MailTransportError.invalidMailbox
            case "missing": throw MailTransportError.missingMessage
            case "stale": throw MailTransportError.staleMailbox
            case "uncertain" where request.op == "move": throw MailTransportError.ambiguousMove
            case "unsupported": throw AppleMailAutomationError.unsupported
            case "size": throw AppleMailAutomationError.sizeLimit
            case "invalid": throw MailTransportError.invalidHeader
            default: throw AppleMailAutomationError.unavailable
            }
        }
        return reply.value
    }
    private static func required<Value: Decodable>(_ request: AppleMailRequest,
                                                  using execute: AppleMailExecutor) async throws -> Value {
        guard let value = try await call(request, using: execute, as: Value.self)
        else { throw AppleMailAutomationError.invalidResponse }
        return value
    }

    // Mail has no IMAP UIDVALIDITY. This tag only detects a locator used in
    // the wrong account/folder; the stored envelope is the authority for writes.
    private func namespace(_ folder: String) -> UInt32 {
        let bytes = SHA256.hash(data: Data((accountID + "\0" + folder).utf8))
        return max(1, bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
    }

    public func folders() async throws -> [RemoteFolder] {
        let rows: [RemoteFolder] = try await Self.required(
            AppleMailRequest(op: "folders", accountID: accountID), using: execute)
        guard Set(rows.map(\.name)).count == rows.count else { throw MailTransportError.invalidMailbox }
        return rows
    }

    /// Ask Mail to check this account's provider. Mail updates its local library asynchronously.
    public func requestNewMail() async throws {
        let accepted: Bool = try await Self.required(
            AppleMailRequest(op: "checkForNewMail", accountID: accountID), using: execute)
        guard accepted else { throw AppleMailAutomationError.invalidResponse }
    }

    private func list(_ request: AppleMailRequest, folder: String) async throws -> FolderInventory {
        let uids: [UInt32] = try await Self.required(request, using: execute)
        guard uids.allSatisfy({ $0 > 0 }), Set(uids).count == uids.count else {
            throw AppleMailAutomationError.invalidResponse
        }
        return FolderInventory(uidValidity: namespace(folder), uids: uids)
    }

    public func inventory(folder: String) async throws -> FolderInventory {
        try await list(AppleMailRequest(op: "inventory", accountID: accountID, folder: folder), folder: folder)
    }
    public func search(folder: String, text: String) async throws -> FolderInventory {
        try await list(AppleMailRequest(op: "search", accountID: accountID, folder: folder, text: text), folder: folder)
    }
    public func lookup(folder: String, messageID: String) async throws -> FolderInventory {
        try await list(AppleMailRequest(op: "lookup", accountID: accountID, folder: folder, messageID: messageID),
                       folder: folder)
    }

    public func fetch(folder: String, uidValidity: UInt32, uids: [UInt32], includeBody: Bool) async throws -> [RemoteMessage] {
        guard uidValidity == namespace(folder) else { throw MailTransportError.staleMailbox }
        guard uids.allSatisfy({ $0 > 0 }) else { throw MailTransportError.missingMessage }
        var result: [RemoteMessage] = []
        let batch = includeBody ? 1 : 128
        for start in stride(from: 0, to: uids.count, by: batch) {
            try Task.checkCancellation()
            let ids = Array(uids[start..<min(start + batch, uids.count)])
            let request = AppleMailRequest(op: "fetch", accountID: accountID, folder: folder, uids: ids, body: includeBody)
            let rows: [MailRow] = try await Self.required(request, using: execute)
            let seen = Set(rows.map(\.uid))
            guard seen.isSubset(of: ids), seen.count == rows.count else { throw AppleMailAutomationError.invalidResponse }
            result += rows.map { $0.message(includeBody: includeBody) }
        }
        return result
    }

    public func fetch(folder: String, uidValidity: UInt32, uid: UInt32, includeBody: Bool,
                      expecting: AppleMailMessageIdentity) async throws -> RemoteMessage {
        guard let row = try await fetch(folder: folder, uidValidity: uidValidity, uids: [uid],
                                        includeBody: includeBody).first else { throw MailTransportError.missingMessage }
        let identity = AppleMailMessageIdentity(messageID: row.messageID, subject: row.subject,
                                                sender: row.sender, date: row.date)
        guard identity == expecting else { throw MailTransportError.staleMailbox }
        return row
    }

    private func verifyMutation(folder: String, uidValidity: UInt32, uid: UInt32,
                                expected: AppleMailMessageIdentity) throws {
        guard uid > 0, uidValidity == namespace(folder), expected.messageID != nil else {
            throw MailTransportError.staleMailbox
        }
    }

    public func move(folder: String, uidValidity: UInt32, uid: UInt32, to: String) async throws -> RemoteLocation? {
        throw MailTransportError.staleMailbox
    }
    public func move(folder: String, uidValidity: UInt32, uid: UInt32, to: String,
                     expecting: AppleMailMessageIdentity) async throws -> RemoteLocation? {
        try verifyMutation(folder: folder, uidValidity: uidValidity, uid: uid, expected: expecting)
        guard to != folder else { throw MailTransportError.invalidMailbox }
        let request = AppleMailRequest(op: "move", accountID: accountID, folder: folder, uid: uid,
                                       destination: to, expected: expecting)
        guard let newID = try await Self.call(request, using: execute, as: UInt32.self), newID > 0 else { return nil }
        return RemoteLocation(folder: to, uidValidity: namespace(to), uid: newID)
    }

    public func setFlags(folder: String, uidValidity: UInt32, uid: UInt32, isRead: Bool?, isFlagged: Bool?) async throws {
        throw MailTransportError.staleMailbox
    }
    public func setFlags(folder: String, uidValidity: UInt32, uid: UInt32, isRead: Bool?, isFlagged: Bool?,
                         expecting: AppleMailMessageIdentity) async throws {
        try verifyMutation(folder: folder, uidValidity: uidValidity, uid: uid, expected: expecting)
        let request = AppleMailRequest(op: "setFlags", accountID: accountID, folder: folder, uid: uid,
                                       read: isRead, flagged: isFlagged, expected: expecting)
        let accepted: Bool = try await Self.required(request, using: execute)
        guard accepted else { throw AppleMailAutomationError.invalidResponse }
    }
    public func createFolder(_ name: String) async throws {
        let accepted: Bool = try await Self.required(
            AppleMailRequest(op: "createFolder", accountID: accountID, folder: name), using: execute)
        guard accepted else { throw MailTransportError.invalidMailbox }
    }
    public func removeDraft(folder: String, uidValidity: UInt32, uid: UInt32) async throws {
        throw AppleMailAutomationError.unsupported
    }
    public func append(_ draft: OutgoingMessage, to folder: String, isDraft: Bool) async throws -> RemoteLocation? {
        throw AppleMailAutomationError.unsupported
    }
    public func waitForChanges(folder: String, timeout: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(timeout.isFinite ? min(max(1, timeout), 1500) : 90))
    }

    public func send(_ draft: OutgoingMessage) async throws -> SubmissionReceipt {
        let email = try draft.asEmail()
        guard email.sender.address.caseInsensitiveCompare(address) == .orderedSame,
              !email.allRecipients.isEmpty else { throw MailTransportError.invalidAddress }
        let staging = FileManager.default.temporaryDirectory.appending(path: "Daymail-submit-" + UUID().uuidString)
        var paths: [String] = []
        defer { if !paths.isEmpty || !draft.attachments.isEmpty { try? FileManager.default.removeItem(at: staging) } }
        do {
            for (index, file) in draft.attachments.enumerated() {
                let folder = staging.appending(path: String(index))
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                let url = folder.appending(path: MessageCodec.safeFileName(file.name))
                try file.data.write(to: url, options: .withoutOverwriting)
                paths.append(url.path)
            }
        } catch { throw MailSubmissionError.temporary }
        let outgoing = AppleMailDraft(from: address, to: draft.to, cc: draft.cc, bcc: draft.bcc, subject: draft.subject,
                                      text: draft.text, attachmentPaths: paths)
        var request = AppleMailRequest(op: "send", accountID: accountID, draft: outgoing)
        if let target = draft.appleMailReplyTarget {
            guard target.accountID == accountID else { throw MailTransportError.staleMailbox }
            let location = target.location
            try verifyMutation(folder: location.folder, uidValidity: location.uidValidity,
                               uid: location.uid, expected: target.identity)
            request.folder = location.folder
            request.uid = location.uid
            request.expected = target.identity
        }
        let accepted = try await Self.call(request, using: execute, as: Bool.self)
        guard accepted == true else { throw MailSubmissionError.uncertain }
        // Mail assigns its own wire Message-ID. Daymail uses this value only as
        // a local submission correlation ID; reconciliation belongs to Mail.
        return SubmissionReceipt(messageID: draft.messageID)
    }
}
