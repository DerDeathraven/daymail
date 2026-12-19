#if DEBUG
import Foundation
import Testing
import MailStore
@testable import DaymailBridge
@_spi(Testing) import MailTransportKit

@MainActor
final class FixtureCredentials {
    private var values: [UUID: String] = [:]
    func environment() -> MailClientEnvironment {
        var env = MailClientEnvironment()
        env.schedulesBackgroundWork = false
        env.setPassword = { self.values[$1] = $0 }
        env.clearPassword = { self.values[$0] = nil }
        env.getPassword = { id in
            guard let value = self.values[id] else { throw MailTransportError.missingPassword }
            return value
        }
        env.makeTransport = { account in
            guard let password = self.values[account.id] else { throw MailTransportError.missingPassword }
            return IMAPSMTPTransport(fixture: account, password: password)
        }
        return env
    }
}

func fixtureAccount(_ user: String) -> AccountSettings {
    var account = AccountSettings()
    account.name = user.capitalized
    account.address = "\(user)@example.org"
    account.username = user
    account.imapHost = "localhost"
    account.imapPort = 48143
    account.smtpHost = "localhost"
    account.smtpPort = 48025
    account.mode = .local
    return account
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["BRIDGE_MAIL_FIXTURE"] == "1"))
func completeMailboxWorkflowSurvivesRestart() async throws {
    // The fixture launcher removes this directory after XCTest exits so SQLite
    // can finish closing its WAL file and outstanding connections first.
    let scratch = try #require(ProcessInfo.processInfo.environment["BRIDGE_MAIL_FIXTURE_DIRECTORY"])
    let directory = URL(fileURLWithPath: scratch).appending(path: UUID().uuidString)
    let creds = FixtureCredentials()
    func newClient() -> MailClient {
        let client = MailClient(directory: directory)
        client.environment = creds.environment()
        return client
    }

    var active: MailClient? = newClient()
    let owner = fixtureAccount("reader")
    let alternate = fixtureAccount("other")
    let subject = "Quarterly receipt \(UUID().uuidString)"
    let archived = "Büro-" + UUID().uuidString
    let form: ComposeDraft = {
        var draft = ComposeDraft()
        draft.accountID = owner.id
        draft.to = alternate.address
        draft.subject = subject
        draft.body = "Please review the attached receipt."
        draft.signature = "Synthetic signature"
        draft.originalMessage = OriginalMessage(sender: "sender@example.org", date: Date(timeIntervalSince1970: 123),
                                                body: "Previous request.\n\n> Earlier request.")
        draft.attachments = [directory.appending(path: "receipt.txt")]
        return draft
    }()

    do {
        let client = try #require(active)
        try await client.perform(.start)
        #expect(!client.state.hasAPIKey)
        try await client.perform(.saveAccount(owner, password: "fixture"))
        try await client.perform(.saveAccount(alternate, password: "fixture"))
        try await client.perform(.synchronize)
        #expect(client.syncIssues.isEmpty)
        #expect(client.state.accounts.count == 2)
        for folder in ["Drafts", "Sent"] where client.roleFolder(folder.lowercased(), account: owner.id) == nil {
            try await client.perform(.createFolder(accountID: owner.id, path: folder))
        }
        try await client.perform(.createFolder(accountID: alternate.id, path: archived))
        try Data("Synthetic attachment content".utf8).write(to: directory.appending(path: "receipt.txt"))
        try await client.perform(.saveDraft(form))
        try await client.perform(.synchronize)
        #expect(client.syncIssues.isEmpty)
        #expect(client.state.drafts.contains(where: { $0.id == form.id }))
        let draftFolder = try #require(client.roleFolder("drafts", account: owner.id))
        let copies = try await client.transport(owner.id).search(folder: draftFolder, text: subject)
        #expect(copies.uids.count == 1)
        let remoteDraft = try #require(try await client.transport(owner.id).fetch(
            folder: draftFolder, uidValidity: copies.uidValidity, uids: copies.uids, includeBody: true).first)
        #expect(remoteDraft.text.replacingOccurrences(of: "\r\n", with: "\n").contains(form.outgoingText))
    }
    active = nil

    let restarted = newClient()
    var arrivalAlerts: [MailAlertEvent] = []
    restarted.configureAlerts(mode: { .all }) { arrivalAlerts.append($0) }
    try await restarted.perform(.start)
    #expect(restarted.state.drafts.contains(where: { $0.id == form.id }))
    #expect(restarted.state.accounts.count == 2)
    try await restarted.perform(.send(form))
    try await waitForOutbox(restarted, id: form.id, phase: .done)
    #expect(restarted.state.outbox.isEmpty)
    try await restarted.perform(.synchronize)
    #expect(restarted.syncIssues.isEmpty)
    let draftFolder = try #require(restarted.roleFolder("drafts", account: owner.id))
    #expect(try await restarted.transport(owner.id).search(folder: draftFolder, text: subject).uids.isEmpty)
    let sent = try #require(restarted.roleFolder("sent", account: owner.id))
    #expect(try await restarted.transport(owner.id).search(folder: sent, text: subject).uids.count == 1)
    try await restarted.perform(.list(.inbox, query: "", more: false))
    let delivered = try #require(restarted.state.messages.first(where: { $0.subject == subject && $0.accountID == alternate.id }))
    #expect(arrivalAlerts.filter { $0.subject == subject }.map(\.id) == [delivered.id])
    #expect(!delivered.isRead)
    try await restarted.perform(.open(delivered.id))
    await restarted.markDisplayedMessageRead(delivered.id)
    let selected = try #require(restarted.state.selected)
    #expect(selected.isRead && restarted.state.messages.first(where: { $0.id == delivered.id })?.isRead == true)
    #expect(selected.body.replacingOccurrences(of: "\r\n", with: "\n").contains(form.outgoingText))
    let attachment = try #require(selected.attachments.first?.localURL)
    #expect(try Data(contentsOf: attachment) == Data("Synthetic attachment content".utf8))

    try await restarted.perform(.flag(delivered.id, true))
    let l = try await restarted.required(delivered.id).location
    let server = try restarted.transport(alternate.id)
    let remote = try #require(try await server.fetch(folder: l.folder, uidValidity: l.validity, uids: [l.uid], includeBody: false).first)
    #expect(remote.isFlagged && remote.isRead)
    try await restarted.perform(.move(delivered.id, folder: archived))
    let journal = try #require(restarted.state.activity.first(where: { $0.canUndo }))
    #expect(try await server.search(folder: archived, text: subject).uids.count == 1)
    try await restarted.perform(.undo(journal.id))
    #expect(try await server.search(folder: archived, text: subject).uids.isEmpty)
    #expect(try await server.search(folder: "INBOX", text: subject).uids.count == 1)
    try await restarted.perform(.list(.flagged, query: "receipt", more: false))
    #expect(restarted.state.messages.contains(where: { $0.id == delivered.id }))

    try await checkConversationDelivery(using: restarted, owner: owner, correspondent: alternate)

    var ambiguousAccount = owner
    ambiguousAccount.smtpPort = 48026
    try await restarted.perform(.saveAccount(ambiguousAccount, password: "fixture"))
    var uncertainDraft = ComposeDraft()
    uncertainDraft.accountID = owner.id
    uncertainDraft.to = alternate.address
    uncertainDraft.subject = "Lost acknowledgement"
    uncertainDraft.body = "Synthetic only"
    try await restarted.perform(.send(uncertainDraft))
    try await waitForOutbox(restarted, id: uncertainDraft.id, phase: .uncertain)

    let again = newClient()
    try await again.perform(.start)
    try await again.perform(.synchronize)
    #expect(again.entries[uncertainDraft.id]?.phase == .uncertain)
    #expect(again.state.outbox.contains(where: { $0.id == uncertainDraft.id }))
    #expect(again.state.activity.contains(where: { $0.id == journal.id && !$0.canUndo }))
    #expect(again.state.cloudPayloads.isEmpty)

    // Stop at the crash boundary: the server accepted the command, while the
    // old client never stored its COPYUID or changed the local message row.
    let beforeCrash = try await again.required(delivered.id)
    let intent = try await again.prepareMove(beforeCrash, to: archived, automatic: false)
    let from = beforeCrash.location
    _ = try await server.move(folder: from.folder, uidValidity: from.validity, uid: from.uid, to: archived)
    let recovered = newClient()
    try await recovered.perform(.start)
    try await recovered.perform(.synchronize)
    #expect(recovered.syncIssues.isEmpty)
    let verified = try #require(recovered.events[intent.eventID])
    #expect(verified.display.title == "Recovered verified move")
    #expect(verified.display.canUndo)
    #expect(try await recovered.required(delivered.id).location == verified.destination)
    try await recovered.perform(.undo(intent.eventID))
    #expect(try await server.search(folder: archived, text: subject).uids.isEmpty)

    // Two new byte-identical copies with the same Message-ID have no unique
    // destination. Recovery must leave both untouched and expose the uncertainty.
    let beforeDuplicate = try await recovered.required(delivered.id)
    let duplicate = try await recovered.prepareMove(beforeDuplicate, to: archived, automatic: false)
    let origin = beforeDuplicate.location
    try copyFixtureMessage(user: alternate.username, from: origin.folder, uid: origin.uid, to: archived)
    _ = try await server.move(folder: origin.folder, uidValidity: origin.validity, uid: origin.uid, to: archived)
    let ambiguous = newClient()
    try await ambiguous.perform(.start)
    try await ambiguous.perform(.synchronize)
    let unresolved = try #require(ambiguous.events[duplicate.eventID])
    #expect(unresolved.display.title == "Move needs review")
    #expect(!unresolved.display.canUndo)
    #expect(unresolved.display.detail.contains("exactly one"))
    #expect(try await server.search(folder: archived, text: subject).uids.count == 2)
    #expect(try await server.search(folder: origin.folder, text: subject).uids.isEmpty)
    #expect(try await ambiguous.pendingMoves(alternate.id).isEmpty)

    try await checkNewsletterDelivery(using: ambiguous, receiving: owner, listMailbox: alternate, reopen: newClient)
}

@MainActor
private func checkConversationDelivery(using client: MailClient, owner: AccountSettings,
                                       correspondent: AccountSettings) async throws {
    let subject = "Conversation " + UUID().uuidString
    if client.roleFolder("sent", account: correspondent.id) == nil {
        try await client.perform(.createFolder(accountID: correspondent.id, path: "Sent"))
    }
    var parent: String?
    var turns = [String]()
    for number in 1...4 {
        let from = number.isMultiple(of: 2) ? owner : correspondent
        let to = number.isMultiple(of: 2) ? correspondent : owner
        var draft = ComposeDraft()
        draft.accountID = from.id
        draft.to = to.address
        draft.subject = subject
        draft.body = "Synthetic turn " + String(number)
        draft.inReplyToID = parent
        if number == 2 { draft.attachments = [client.directory.appending(path: "receipt.txt")] }
        // Wire dates have one-second precision. Give this fixture distinct chronological positions.
        if number > 1 { try await Task.sleep(for: .seconds(1)) }
        try await client.perform(.send(draft))
        try await waitForOutbox(client, id: draft.id, phase: .done)
        try await client.perform(.synchronize)
        let wireID = try await client.outgoing(draft).messageID
        let delivery = try await client.transport(to.id).lookup(folder: "INBOX", messageID: wireID)
        let uid = try #require(delivery.uids.first)
        let address = MailLocation(try #require(UUID(uuidString: to.id)), "INBOX", delivery.uidValidity, uid)
        parent = try #require(try await client.repository.byLocation(address)).id
        turns.append(wireID)
    }
    try await client.perform(.list(.accountInbox(accountID: owner.id), query: subject, more: false))
    // Secondary folders rotate during large syncs; allow the last Sent copy to be indexed.
    for _ in 0..<4 where client.state.messages.first?.conversationCount != 4 {
        try await client.perform(.synchronize)
    }
    let row = try #require(client.state.messages.first)
    #expect(client.state.messages.count == 1 && row.conversationCount == 4)
    try await client.perform(.open(row.id))
    try #require(client.state.conversation.count == 4)
    #expect(client.state.conversation.map(\.isConversationSent) == [false, true, false, true])
    let actualWireIDs = try await client.repository.conversationMembers(client.required(row.id)).map {
        try JSONDecoder().decode(MailHeader.self, from: $0.header).messageID
    }
    #expect(actualWireIDs == turns.map(Optional.some))
    let second = try await client.conversationMessage(client.state.conversation[1].id, anchorID: row.id)
    #expect(second.body.contains("Synthetic turn 2") && second.attachments.first?.name == "receipt.txt")
    #expect(client.state.selected?.id == row.id && row.id == client.state.conversation[2].id)
    #expect(!client.state.conversation[0].isRead && !client.state.conversation[2].isRead)
}

@MainActor
private func checkNewsletterDelivery(using client: MailClient, receiving: AccountSettings, listMailbox: AccountSettings,
                                     reopen: () -> MailClient) async throws {
    var receivingAlias = receiving
    receivingAlias.address = "reader-alias@example.org"
    var submitted: [(jobID: String, messageID: String, wireID: String, token: String, uncertain: Bool)] = []
    let remoteMailbox = try client.transport(listMailbox.id)
    let accountUUID = try #require(UUID(uuidString: receiving.id))
    for lostAcknowledgement in [false, true] {
        receivingAlias.smtpPort = lostAcknowledgement ? 48026 : 48025
        try await client.perform(.saveAccount(receivingAlias, password: "fixture"))
        let token = "leave-" + UUID().uuidString.lowercased()
        try appendFixtureNewsletter(token)
        try await client.perform(.synchronize)
        let incoming = try await client.transport(receiving.id).lookup(folder: "INBOX", messageID: "<\(token)@publisher.example>")
        let uid = try #require(incoming.uids.first)
        let row = try #require(try await client.repository.byLocation(MailLocation(accountUUID, "INBOX", incoming.uidValidity, uid)))
        try await client.perform(.unsubscribe(row.id))
        let job = try #require(client.state.unsubscribeJobs.first { $0.messageID == row.id })
        await client.unsubscribeTasks[job.id]?.value
        let cached = try #require(try await client.repository.body(row.id))
        let newsletter = try PropertyListDecoder().decode(RemoteMessage.self, from: cached)
        let options = newsletter.unsubscribeOptions
        let original = String(decoding: newsletter.raw?.prefix(1800) ?? Data(), as: UTF8.self)
        try #require(options.headerMail?.subject == token && options.headerMail?.address == listMailbox.address,
                     "IMAP failed to preserve the synthetic RFC unsubscribe command. Body issue: \(newsletter.bodyIssue ?? "none"). Synthetic source: \(original)")
        let phase: OutboxEntry.Phase = lostAcknowledgement ? .uncertain : .done
        try await waitForOutbox(client, id: job.id, phase: phase)
        let command = try #require(client.entries[job.id]?.draft)
        let message = try await client.outgoing(command)
        #expect(command.accountID == receiving.id && command.subject == token && command.body == "remove")
        #expect(client.state.unsubscribeJobs.first { $0.id == job.id }?.phase == (lostAcknowledgement ? .needsUser : .requested))
        let delivery = try await remoteMailbox.lookup(folder: "INBOX", messageID: message.messageID)
        if lostAcknowledgement {
            #expect(delivery.uids.isEmpty)
        } else {
            try #require(delivery.uids.count == 1)
            let wire = try #require(try await remoteMailbox.fetch(folder: "INBOX", uidValidity: delivery.uidValidity,
                                                                  uids: delivery.uids, includeBody: true).first)
            #expect(wire.sender == receivingAlias.address && wire.to == [listMailbox.address])
            #expect(wire.subject == token && wire.text.trimmingCharacters(in: .whitespacesAndNewlines) == "remove")
        }
        submitted.append((job.id, row.id, message.messageID, token, lostAcknowledgement))
    }

    // Restore a working SMTP endpoint before restarting. A replay would now reach the list.
    receivingAlias.smtpPort = 48025
    try await client.perform(.saveAccount(receivingAlias, password: "fixture"))
    let recovered = reopen()
    try await recovered.perform(.start)
    for item in submitted { try await recovered.perform(.unsubscribe(item.messageID)) }
    try await recovered.perform(.synchronize)
    for item in submitted {
        #expect(recovered.entries[item.jobID]?.phase == (item.uncertain ? .uncertain : .done))
        #expect(recovered.state.unsubscribeJobs.first { $0.id == item.jobID }?.phase == (item.uncertain ? .needsUser : .requested))
        #expect(try await remoteMailbox.lookup(folder: "INBOX", messageID: item.wireID).uids.count == (item.uncertain ? 0 : 1))
        #expect(recovered.state.activity.allSatisfy { !($0.title + $0.detail).contains(item.token) })
    }
}

/// Seed an original message with the list headers an IMAP client receives.
private func appendFixtureNewsletter(_ token: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-c", """
        import imaplib, sys
        from email.message import EmailMessage
        from email.policy import SMTP
        from email.utils import formatdate
        token = sys.argv[1]
        mail = EmailMessage(policy=SMTP.clone(max_line_length=998))
        mail['From'] = 'dispatch@publisher.example'
        mail['To'] = 'reader-alias@example.org'
        mail['Date'] = formatdate(localtime=True)
        mail['Subject'] = 'Synthetic subscription'
        mail['Message-ID'] = f'<{token}@publisher.example>'
        mail['List-Id'] = f'News <{token}.publisher.example>'
        mail['List-Unsubscribe'] = f'<mailto:other@example.org?subject={token}&body=remove>'
        mail.set_content('Your monthly dispatch.')
        with imaplib.IMAP4('127.0.0.1', 48143) as server:
            server.login('reader', 'fixture')
            assert server.append('INBOX', None, None, mail.as_bytes())[0] == 'OK'
        """, token]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
}

// This loopback-only helper simulates a second mail client's COPY with the
// standard library. The fixture username is synthetic and fixed by its launcher.
private func copyFixtureMessage(user: String, from folder: String, uid: UInt32, to target: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    // Use GreenMail's full wire name, including its namespace prefix. The
    // synthetic archive ends in a UUID and contains no spaces.
    process.arguments = ["-c", """
        import imaplib, sys
        user, folder, uid, target = sys.argv[1:]
        assert user == 'other' and folder.upper() == 'INBOX'
        with imaplib.IMAP4('127.0.0.1', 48143) as server:
            server.login(user, 'fixture')
            assert server.select('INBOX')[0] == 'OK'
            names = [entry.rsplit(b' ', 1)[-1].strip(b'"') for entry in server.list()[1] if target[-36:].encode() in entry]
            assert len(names) == 1, names
            status, details = server.uid('COPY', uid, b'"' + names[0] + b'"')
            assert status == 'OK', details
        """, user, folder, String(uid), target]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
}

@MainActor
private func waitForOutbox(_ client: MailClient, id: String, phase: OutboxEntry.Phase) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(15)
    while client.entries[id]?.phase != phase, clock.now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    let job = client.state.unsubscribeJobs.first { $0.id == id }
    try #require(client.entries[id]?.phase == phase,
                 "Actual Outbox status: \(client.entries[id]?.note ?? "missing"). Unsubscribe: \(job?.phase.rawValue ?? "n/a") \(job?.detail ?? "")")
}
#endif
