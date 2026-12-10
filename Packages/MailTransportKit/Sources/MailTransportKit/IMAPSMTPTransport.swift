import Foundation
import SwiftMail

public protocol MailTransport: Sendable {
    func folders() async throws -> [RemoteFolder]
    func inventory(folder: String) async throws -> FolderInventory
    func fetch(folder: String, uidValidity: UInt32, uids: [UInt32], includeBody: Bool) async throws -> [RemoteMessage]
    func move(folder: String, uidValidity: UInt32, uid: UInt32, to: String) async throws -> RemoteLocation?
    func createFolder(_ name: String) async throws
    func search(folder: String, text: String) async throws -> FolderInventory
    func lookup(folder: String, messageID: String) async throws -> FolderInventory
    func setFlags(folder: String, uidValidity: UInt32, uid: UInt32, isRead: Bool?, isFlagged: Bool?) async throws
    func removeDraft(folder: String, uidValidity: UInt32, uid: UInt32) async throws
    func append(_ draft: OutgoingMessage, to folder: String, isDraft: Bool) async throws -> RemoteLocation?
    func waitForChanges(folder: String, timeout: TimeInterval) async throws
    func send(_ draft: OutgoingMessage) async throws -> SubmissionReceipt
}

/// Each operation owns its selected IMAP session across suspension points. An IDLE
/// wakeup or a concurrent UI action cannot redirect a command into another mailbox.
public actor IMAPSMTPTransport: MailTransport {
    public let account: TransportAccount
    private let password: @Sendable () throws -> String
    private let imapSecurity: MailTransportSecurity
    private let smtpSecurity: MailTransportSecurity
    private var availableConnection: IMAPServer?

    public init(account: TransportAccount) {
        self.account = account
        self.password = { try MailCredentials.get(for: account.id) }
        self.imapSecurity = account.imap.startTLS ? .startTLS : .implicitTLS
        self.smtpSecurity = account.smtp.startTLS ? .startTLS : .implicitTLS
    }

    #if DEBUG
    /// Internal loopback fixture. Production builds permit only validated TLS.
    @_spi(Testing) public init(fixture account: TransportAccount, password: String) {
        precondition(account.imap.host == "localhost" && account.smtp.host == "localhost")
        self.account = account
        self.password = { password }
        self.imapSecurity = .plainText
        self.smtpSecurity = .plainText
    }
    #endif

    static func validate(_ endpoint: MailEndpoint) throws {
        // NIOSSL does not pass IP literals as its serverHostname. Use a DNS name so
        // the certificate's identity is checked for every production connection.
        let name = endpoint.host
        let valid = !name.isEmpty && name.utf8.count <= 253 && !name.allSatisfy({ $0.isNumber || $0 == "." })
            && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { byte in
                    (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45
                }
            }
        guard valid, (1...65535).contains(endpoint.port) else { throw MailTransportError.invalidEndpoint }
    }

    deinit {
        if let server = availableConnection { Task { try? await server.disconnect() } }
    }

    private func borrowConnection() async throws -> IMAPServer {
        // Remove the connection from the pool before any await. The borrower
        // exclusively owns its selected mailbox until the operation finishes.
        if let pooled = availableConnection {
            availableConnection = nil
            if await pooled.isConnected { return pooled }
            try? await pooled.disconnect()
        }
        try Self.validate(account.imap)
        let credentials = try password()
        let server = IMAPServer(host: account.imap.host, port: account.imap.port, transportSecurity: imapSecurity,
                                minimumCommandTimeoutSeconds: 30)
        await server.setReconnectsInsideCommands(false)
        do {
            try await server.connect()
            try await server.login(username: account.username, password: credentials)
            return server
        } catch {
            try? await server.disconnect()
            throw error
        }
    }

    private func withIMAP<T: Sendable>(_ operation: (IMAPServer) async throws -> T) async throws -> T {
        let server = try await borrowConnection()
        do {
            let result = try await operation(server)
            if availableConnection == nil { availableConnection = server }
            else { try? await server.disconnect() }
            return result
        } catch {
            try? await server.disconnect()
            throw error
        }
    }

    public func folders() async throws -> [RemoteFolder] {
        try await withIMAP { server in
            let folders = try await server.listMailboxes()
            let special = [(folders.inbox, "inbox"), (folders.sent, "sent"), (folders.drafts, "drafts"),
                           (folders.junk, "junk"), (folders.trash, "trash"), (folders.archive, "archive")]
            return folders.filter(\.isSelectable).map { mailbox in
                RemoteFolder(name: MailboxName.decode(mailbox.name), role: special.first { $0.0?.name == mailbox.name }?.1)
            }
        }
    }

    public func inventory(folder: String) async throws -> FolderInventory {
        try await find(folder: folder, criteria: [.all])
    }

    public func search(folder: String, text: String) async throws -> FolderInventory {
        try await find(folder: folder, criteria: [.text(text)])
    }

    private func find(folder: String, criteria: [SearchCriteria]) async throws -> FolderInventory {
        try await withIMAP { server in
            let selection = try await server.examineMailbox(MailboxName.encode(folder))
            guard selection.uidValidity.value > 0 else { throw MailTransportError.staleMailbox }
            let matches: [UID] = try await server.search(criteria: criteria, sortCriteria: [])
            return FolderInventory(uidValidity: selection.uidValidity.value, uids: matches.map(\.value))
        }
    }

    public func lookup(folder: String, messageID: String) async throws -> FolderInventory {
        try await withIMAP { server in
            let selection = try await server.examineMailbox(MailboxName.encode(folder))
            guard selection.uidValidity.value > 0 else { throw MailTransportError.staleMailbox }
            let candidates: [UID] = try await server.search(criteria: [.header("Message-ID", messageID)], sortCriteria: [])
            var matches: [UInt32] = []
            for start in stride(from: 0, to: candidates.count, by: 200) {
                let set = UIDSet(Array(candidates[start..<min(start + 200, candidates.count)]))
                let infos = try await server.fetchMessageInfosBulk(using: set, options: [.envelope])
                matches += infos.filter { $0.messageId?.description == messageID }.compactMap { $0.uid?.value }
            }
            return FolderInventory(uidValidity: selection.uidValidity.value, uids: matches)
        }
    }

    public func fetch(folder: String, uidValidity: UInt32, uids: [UInt32], includeBody: Bool) async throws -> [RemoteMessage] {
        if uids.isEmpty { return [] }
        guard !uids.contains(0) else { throw MailTransportError.missingMessage }
        return try await withIMAP { server in
            let selection = try await server.examineMailbox(MailboxName.encode(folder))
            try Self.verify(selection, expected: uidValidity)
            var records: [RemoteMessage] = []
            for start in stride(from: 0, to: uids.count, by: 200) {
                try Task.checkCancellation()
                let subset = uids[start..<min(start + 200, uids.count)].map(UID.init)
                let set = UIDSet(subset)
                let headers = try await server.fetchMessageInfosBulk(using: set, options: [.envelope, .internalDate, .flags, .size],
                                                                   headerFields: ["References"], limits: .init(maximumReplies: 500, maximumPayloadBytes: 2_000_000))
                for header in headers {
                    guard let uid = header.uid, set.contains(uid) else { continue }
                    var record = MessageCodec.metadata(header, uid: uid.value)
                    if includeBody {
                        if let size = header.size, size <= MessageCodec.maximumMessageBytes {
                            try Task.checkCancellation()
                            let raw = try await server.fetchRawMessage(identifier: uid, timeoutSeconds: 90)
                            do {
                                let decoded = try MessageCodec.parse(raw, uid: uid.value)
                                record.text = decoded.text
                                record.htmlBody = decoded.htmlBody
                                if let parsed = decoded.bcc, !parsed.isEmpty { record.bcc = parsed }
                                record.attachments = decoded.attachments
                                record.references = decoded.references
                                record.bodyIssue = decoded.bodyIssue
                                record.raw = raw
                            } catch {
                                record.raw = raw.count <= MessageCodec.maximumMessageBytes ? raw : nil
                                record.bodyIssue = "Message content could not be decoded."
                            }
                        } else {
                            record.bodyIssue = "Body omitted because its size is unknown or exceeds 32 MiB."
                        }
                    }
                    records.append(record)
                }
            }
            return records
        }
    }

    public func createFolder(_ name: String) async throws {
        try await withIMAP { try await $0.createMailbox(MailboxName.encode(name)) }
    }

    private static func verify(_ selection: Mailbox.Selection, expected: UInt32) throws {
        guard expected != 0, selection.uidValidity.value == expected else { throw MailTransportError.staleMailbox }
    }

    private func mutate<T: Sendable>(folder: String, uidValidity: UInt32, uid: UInt32,
                                     operation: (IMAPServer, UID, MessageInfo) async throws -> T) async throws -> T {
        guard uid != 0 else { throw MailTransportError.missingMessage }
        return try await withIMAP { server in
            let selection = try await server.selectMailbox(MailboxName.encode(folder))
            try Self.verify(selection, expected: uidValidity)
            guard !selection.isReadOnly else { throw MailTransportError.staleMailbox }
            let id = UID(uid)
            guard let info = try await server.fetchMessageInfo(for: id, options: .uidFlagsOnly), info.uid == id else {
                throw MailTransportError.missingMessage
            }
            return try await operation(server, id, info)
        }
    }

    public func move(folder: String, uidValidity: UInt32, uid: UInt32, to destination: String) async throws -> RemoteLocation? {
        guard destination != folder else { throw MailTransportError.invalidMailbox }
        let target = try MailboxName.encode(destination)
        return try await mutate(folder: folder, uidValidity: uidValidity, uid: uid) { server, id, info in
            guard !info.flags.contains(.deleted) else { throw MailTransportError.missingMessage }
            let native = await server.supportsMove
            let targeted = await server.supportsUIDPlus
            guard native || targeted else { throw MailTransportError.unsafeMove }
            do {
                let proof = try await server.move(message: id, to: target, fallback: native ? .disabled : .copyStoreExpunge)
                guard let proof, let mapped = proof.mapping.first(where: { $0.source == id }) else { return nil }
                return RemoteLocation(folder: destination, uidValidity: proof.destinationUIDValidity.value, uid: mapped.destination.value)
            } catch {
                // A failed command may still have copied, moved, or marked the message.
                throw MailTransportError.ambiguousMove
            }
        }
    }

    public func setFlags(folder: String, uidValidity: UInt32, uid: UInt32, isRead: Bool?, isFlagged: Bool?) async throws {
        try await mutate(folder: folder, uidValidity: uidValidity, uid: uid) { server, id, _ in
            let set = UIDSet(id)
            if let isRead { try await server.store(flags: [.seen], on: set, operation: isRead ? .add : .remove) }
            if let isFlagged { try await server.store(flags: [.flagged], on: set, operation: isFlagged ? .add : .remove) }
        }
    }

    public func removeDraft(folder: String, uidValidity: UInt32, uid: UInt32) async throws {
        try await mutate(folder: folder, uidValidity: uidValidity, uid: uid) { server, id, info in
            guard info.flags.contains(.draft), await server.supportsUIDPlus else { throw MailTransportError.unsafeMove }
            let target = UIDSet(id)
            try await server.store(flags: [.deleted], on: target, operation: .add)
            try await server.expunge(messages: target)
        }
    }

    public func append(_ draft: OutgoingMessage, to folder: String, isDraft: Bool) async throws -> RemoteLocation? {
        let email = try draft.asEmail()
        return try await withIMAP { server in
            let result = try await server.append(email: email, to: MailboxName.encode(folder), flags: isDraft ? [.draft, .seen] : [.seen])
            guard let validity = result.uidValidity, let uid = result.firstUID else { return nil }
            return RemoteLocation(folder: folder, uidValidity: validity.value, uid: uid.value)
        }
    }

    public func send(_ draft: OutgoingMessage) async throws -> SubmissionReceipt {
        try Self.validate(account.smtp)
        let email = try draft.asEmail()
        guard email.sender.address.caseInsensitiveCompare(account.address) == .orderedSame,
              !email.allRecipients.isEmpty else { throw MailTransportError.invalidAddress }
        let server = SMTPServer(host: account.smtp.host, port: account.smtp.port, transportSecurity: smtpSecurity)
        let secret = try password()
        do {
            try await server.connect()
            try await server.login(username: account.username, password: secret)
        } catch {
            try? await server.disconnect()
            if case SMTPError.authenticationFailed = error { throw MailTransportError.authenticationFailed }
            // No envelope or message data has been sent yet.
            throw MailSubmissionError.temporary
        }
        do {
            _ = try await server.sendEmail(email)
            try? await server.disconnect()
            return SubmissionReceipt(messageID: draft.messageID)
        } catch {
            try? await server.disconnect()
            if let error = error as? SMTPSendError {
                switch error.retryDisposition {
                case .unsafeToRetry: throw MailSubmissionError.uncertain
                case .permanent: throw MailSubmissionError.rejected
                case .retryable: throw MailSubmissionError.temporary
                }
            }
            // SwiftMail wraps every error after MAIL FROM in SMTPSendError.
            // These plain errors can only arise while preparing the envelope.
            if let smtp = error as? SMTPError {
                switch smtp {
                case .connectionFailed: throw MailSubmissionError.temporary
                default: throw MailSubmissionError.rejected
                }
            }
            if error is CancellationError { throw MailSubmissionError.temporary }
            throw MailSubmissionError.uncertain
        }
    }

    public func waitForChanges(folder: String, timeout: TimeInterval) async throws {
        let seconds = timeout.isFinite ? min(max(1, timeout), 1500) : 60
        try await withIMAP { server in
            let capabilities = try await server.fetchCapabilities()
            guard capabilities.contains(.idle) else {
                try await Task.sleep(for: .seconds(seconds))
                return
            }
            let session = try await server.idle(on: MailboxName.encode(folder))
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { for await _ in session.events { return } }
                    group.addTask { try await Task.sleep(for: .seconds(seconds)) }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
                try await session.done()
            } catch {
                try? await session.done()
                throw error
            }
        }
    }
}
