import Foundation
import MailStore
import Testing
@testable import DaymailBridge
@testable import MailTransportKit

/// Acts as Mail's Apple event endpoint. Tests exercise the normal bridge,
/// adapter and SQLite journal without launching Mail or using a real account.
private actor ScriptedMail {
    private(set) var submissions: [String] = []
    private(set) var lastDraft: AppleMailDraft?
    private var listCommand: String?
    private var dropAck = false
    private(set) var staleMutations: [String] = []
    private(set) var markedRead = false
    private(set) var readRequests: [Bool] = []
    private var offline = false
    private var markedFlagged = false
    private var occupant: String?
    private var headerIDs: [String] = []
    private var vanishOnFetch = false
    private var beforeFetchReturns: (@MainActor @Sendable (Bool) async throws -> Void)?
    private var folder = "INBOX"
    private let uid: UInt32 = 41

    func placeInSameSlot(_ identifier: String) {
        occupant = identifier
        folder = "INBOX"
        markedRead = false
        markedFlagged = false
        listCommand = nil
        dropAck = false
    }

    func placeNewsletter(command: String, dropAck: Bool) {
        placeInSameSlot("news")
        listCommand = command
        self.dropAck = dropAck
    }

    func supplyHeaderIDs(_ ids: [String]) { headerIDs = ids }
    func removeBeforeBodyFetch() { vanishOnFetch = true }
    func setOffline(_ value: Bool) { offline = value }
    func onNextFetch(_ action: @escaping @MainActor @Sendable (Bool) async throws -> Void) {
        beforeFetchReturns = action
    }

    private func reply(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "value": value])
    }

    func execute(_ request: AppleMailRequest) async throws -> Data {
        guard request.accountID == "mail-work" else { throw AppleMailAutomationError.accountUnavailable }
        switch request.op {
        case "checkForNewMail":
            return try reply(true)
        case "folders":
            return Data(#"{"ok":true,"value":[{"name":"INBOX","role":"inbox"},{"name":"Sent","role":"sent"},{"name":"Drafts","role":"drafts"},{"name":"Archive","role":"archive"}]}"#.utf8)
        case "inventory":
            return try reply(occupant != nil && request.folder == folder ? [uid] : [])
        case "lookup":
            let id = request.messageID?.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            return try reply(request.folder == folder && occupant.map { $0 + "@example.org" } == id ? [uid] : [])
        case "fetch":
            guard let tag = occupant, request.folder == folder, request.uids?.contains(uid) == true else {
                return try reply([])
            }
            let id = tag + "@example.org"
            var row: [String: Any] = ["uid": uid, "subject": "Synthetic " + tag, "sender": id,
                                      "messageID": id, "timestamp": 1_700_000_000, "read": markedRead, "flagged": markedFlagged]
            if request.body == false, !headerIDs.isEmpty { row["messageID"] = headerIDs.removeFirst() }
            if request.body == true {
                if vanishOnFetch {
                    occupant = nil
                    return Data(#"{"ok":false,"code":"missing"}"#.utf8)
                }
                var headers = ["From: " + id, "To: alias@example.org", "Subject: Synthetic " + tag,
                               "Message-ID: <" + id + ">", "Content-Type: text/plain; charset=UTF-8"]
                if let listCommand {
                    headers += ["List-Id: News <news.publisher.example>",
                                "List-Unsubscribe: <mailto:leave@publisher.example?subject=\(listCommand)&body=remove>"]
                }
                row["source"] = (headers + ["", "Body of " + tag, ""]).joined(separator: "\r\n")
            }
            let snapshot = try reply([row])
            let action = beforeFetchReturns
            beforeFetchReturns = nil
            try await action?(request.body == true)
            return snapshot
        case "setFlags", "move":
            let tag = try #require(occupant)
            let id = tag + "@example.org"
            let live = AppleMailMessageIdentity(messageID: id, subject: "Synthetic " + tag, sender: id,
                                               date: Date(timeIntervalSince1970: 1_700_000_000))
            _ = try #require(request.expected, "Every mutation must supply the cached identity")
            guard request.expected == live, request.uid == uid, request.folder == folder else {
                staleMutations.append(request.op)
                return Data(#"{"ok":false,"code":"stale"}"#.utf8)
            }
            if request.op == "move" {
                folder = try #require(request.destination)
                return try reply(uid)
            }
            if let read = request.read {
                readRequests.append(read)
                if offline { throw AppleMailAutomationError.unavailable }
                markedRead = read
            }
            if let flagged = request.flagged { markedFlagged = flagged }
            return try reply(true)
        case "send":
            let draft = try #require(request.draft)
            #expect(draft.from == "alias@example.org")
            lastDraft = draft
            submissions.append(draft.subject)
            if dropAck || draft.subject == "Unacknowledged" { return Data(#"{"ok":false,"code":"uncertain"}"#.utf8) }
            return Data(#"{"ok":true,"value":true}"#.utf8)
        default:
            Issue.record("Unexpected Apple Mail operation: \(request.op)")
            throw AppleMailAutomationError.unsupported
        }
    }
}

@MainActor @Test
func displayingCachedMailOfflineQueuesOneReadAndRetriesAfterRestart() async throws {
    let f = LinkedAccountsFixture()
    defer { try? FileManager.default.removeItem(at: f.directory) }
    let client = f.client()
    try await client.perform(.start)
    let account = try await f.connect(client)
    await f.mail.placeInSameSlot("original")
    try await client.perform(.synchronize)
    let id = try #require(client.state.messages.first?.id)
    await f.mail.setOffline(true)
    let preview = try await client.notificationPreview(id, accountID: account.id)
    #expect(!preview.isRead)
    #expect(await f.mail.readRequests.isEmpty)
    try await client.openNotificationMessage(id)
    await client.markDisplayedMessageRead(id)
    #expect(client.state.selected?.isRead == true && client.state.messages.first?.isRead == true)
    #expect(client.state.selected?.body.contains("Body of original") == true)
    #expect(client.state.accountSync[account.id]?.issue != nil)
    #expect(client.flagIntents[id]?.read == true)
    await client.markDisplayedMessageRead(id)
    #expect(await f.mail.readRequests == [true])

    await f.mail.setOffline(false)
    let restarted = f.client()
    try await restarted.perform(.start)
    #expect(restarted.state.messages.first?.isRead == true)
    try await restarted.perform(.synchronize)
    #expect(await f.mail.markedRead)
    #expect(restarted.flagIntents.isEmpty && restarted.syncIssues.isEmpty)
    try await restarted.perform(.open(id))
    await restarted.markDisplayedMessageRead(id)
    #expect(await f.mail.readRequests == [true, true])
    try await restarted.perform(.read(id, false))
    try await restarted.refreshVisible(id)
    #expect(restarted.state.selected?.isRead == false)
    #expect(await f.mail.readRequests == [true, true, false])
}

@MainActor @Test(arguments: [false, true])
func markAsReadSurvivesOlderFetch(body: Bool) async throws {
    let f = LinkedAccountsFixture()
    defer { try? FileManager.default.removeItem(at: f.directory) }
    let client = f.client()
    try await client.perform(.start)
    let account = try await f.connect(client)
    await f.mail.placeInSameSlot("original")
    let transport = try client.transport(account.id)
    let inventory = try await transport.inventory(folder: "INBOX")
    let header = try #require(try await transport.fetch(folder: "INBOX", uidValidity: inventory.uidValidity,
                                                       uids: inventory.uids, includeBody: false).first)
    let location = MailLocation(try #require(UUID(uuidString: account.id)), "INBOX", inventory.uidValidity, header.uid)
    let id = try await client.cache(header, in: location, body: false, historical: true)
    try await client.perform(.list(.inbox, query: "", more: false))
    if !body { try await client.perform(.open(id)) }
    await f.mail.onNextFetch { isBody in
        #expect(isBody == body)
        try await client.perform(.read(id, true))
        #expect(client.state.messages.first?.isRead == true)
    }
    if body {
        let preview = try await client.notificationPreview(id, accountID: account.id)
        #expect(preview.isRead && preview.body.contains("Body of original"))
        try await client.perform(.list(.inbox, query: "", more: false))
    } else {
        try await client.perform(.synchronize)
        #expect(client.state.selected?.isRead == true)
        #expect(client.state.conversation.first?.isRead == true)
    }
    #expect(await f.mail.markedRead)
    #expect(try await client.required(id).read)
    #expect(client.state.messages.first?.isRead == true)
    #expect(client.flagIntents.isEmpty)

    // A later provider change should still sync back to Daymail.
    await f.mail.placeInSameSlot("original")
    try await client.perform(.synchronize)
    #expect(client.state.messages.first?.isRead == false)
}

@MainActor @Test(arguments: [false, true])
func linkedSyncRechecksAStaleHeaderBeforeCachingTheBody(changesAgain: Bool) async throws {
    let f = LinkedAccountsFixture()
    defer { try? FileManager.default.removeItem(at: f.directory) }
    let client = f.client()
    try await client.perform(.start)
    let account = try await f.connect(client)
    let uuid = try #require(UUID(uuidString: account.id))
    await f.mail.placeInSameSlot("actual")
    await f.mail.supplyHeaderIDs(changesAgain ? ["old@example.org", "another@example.org"] : ["old@example.org"])
    try await client.perform(.synchronize)
    let rows = try await client.repository.page(filter: .account(uuid))
    let row = try #require(rows.first)
    #expect(rows.count == 1 && row.historical && !row.read)
    #expect(try client.appleIdentity(row).messageID == (changesAgain ? "old@example.org" : "actual@example.org"))
    #expect(row.complete == !changesAgain)
    #expect(client.syncIssues.isEmpty == !changesAgain)
    if changesAgain {
        #expect(try await client.repository.body(row.id) == nil)
    } else {
        #expect(try await client.hydrate(row).text.contains("Body of actual"))
    }
}

@MainActor @Test
func linkedMessageRemovedDuringDownloadWaitsForInventoryBeforeDeletion() async throws {
    let f = LinkedAccountsFixture()
    defer { try? FileManager.default.removeItem(at: f.directory) }
    let client = f.client()
    try await client.perform(.start)
    let account = try await f.connect(client)
    let uuid = try #require(UUID(uuidString: account.id))
    await f.mail.placeInSameSlot("vanishing")
    await f.mail.removeBeforeBodyFetch()
    try await client.perform(.synchronize)
    let row = try #require(try await client.repository.page(filter: .account(uuid)).first)
    #expect(!row.complete && client.syncIssues.isEmpty)
    await #expect(throws: MailTransportError.self) { try await client.hydrate(row) }
    try await client.perform(.synchronize)
    #expect(try await client.repository.message(row.id) == nil)
    #expect(client.syncIssues.isEmpty)
}

@MainActor @Test
func reusedMailRecordCannotReceivePriorFlagsMovesOrCorrection() async throws {
    let f = LinkedAccountsFixture()
    defer { try? FileManager.default.removeItem(at: f.directory) }
    let client = f.client()
    try await client.perform(.start)
    let account = try await f.connect(client)
    let uuid = try #require(UUID(uuidString: account.id))
    await f.mail.placeInSameSlot("original")
    try await client.perform(.synchronize)
    let original = try #require(try await client.repository.page(filter: .account(uuid)).first)
    try await client.perform(.open(original.id))
    #expect(client.state.selected?.body.contains("Body of original") == true)
    #expect(client.state.selected?.sender == "original@example.org")
    try await client.perform(.correct(original.id, attention: true, review: true))
    try await client.perform(.read(original.id, true))
    #expect(await f.mail.markedRead)

    await f.mail.placeInSameSlot("replacement")
    await #expect(throws: MailTransportError.self) {
        try await client.perform(.flag(original.id, true))
    }
    await #expect(throws: MailTransportError.self) {
        try await client.perform(.move(original.id, folder: "Archive"))
    }
    #expect(await f.mail.staleMutations == ["setFlags", "move"])
    try await client.perform(.synchronize)
    #expect(try await client.repository.message(original.id) == nil)
    let replacement = try #require(try await client.repository.byLocation(original.location))
    #expect(replacement.id != original.id && replacement.historical)
    #expect(!replacement.read && !replacement.flagged)
    #expect(client.assessment(replacement).correction == nil)
    try await client.perform(.open(replacement.id))
    #expect(client.state.selected?.body.contains("Body of replacement") == true)
    #expect(client.state.selected?.sender == "replacement@example.org")
}

@MainActor
private final class LinkedAccountsFixture {
    let directory = FileManager.default.temporaryDirectory.appending(path: "DaymailAppleTests-" + UUID().uuidString)
    let mail = ScriptedMail()
    var discoveries = 0
    var denyDiscovery = false
    var accountKeychainAccesses: [UUID] = []

    func client() -> MailClient {
        let client = MailClient(directory: directory)
        var env = MailClientEnvironment()
        env.schedulesBackgroundWork = false
        env.appleMailAccounts = {
            self.discoveries += 1
            if self.denyDiscovery { throw AppleMailAutomationError.permissionDenied }
            return [AppleMailAccount(id: "mail-work", name: "Work", addresses: ["main@example.org", "alias@example.org"])]
        }
        let endpoint = mail
        env.makeAppleMailTransport = { id, address in
            AppleMailTransport(accountID: id, address: address) { request in try await endpoint.execute(request) }
        }
        env.makeTransport = { _ in
            Issue.record("A linked account attempted a direct server connection")
            throw MailTransportError.missingPassword
        }
        env.getPassword = { id in
            if id != MailClient.apiKeyID { self.accountKeychainAccesses.append(id) }
            throw MailTransportError.missingPassword
        }
        env.setPassword = { _, id in self.accountKeychainAccesses.append(id) }
        env.clearPassword = { id in self.accountKeychainAccesses.append(id) }
        client.environment = env
        return client
    }

    func connect(_ client: MailClient) async throws -> AccountSettings {
        try await client.perform(.discoverAppleMailAccounts)
        try await client.perform(.connectAppleMailAccount(id: "mail-work", address: "ALIAS@example.org"))
        return try #require(client.state.accounts.first?.settings)
    }
}

@MainActor @Test
func linksOnlyDiscoveredAccountsAndKeepsSignInInAppleMail() async throws {
    let f = LinkedAccountsFixture()
    defer { try? FileManager.default.removeItem(at: f.directory) }
    let client = f.client()
    try await client.perform(.start)
    #expect(f.discoveries == 0)
    await #expect(throws: StoreError.self) {
        try await client.perform(.connectAppleMailAccount(id: "mail-work", address: "alias@example.org"))
    }
    var selected = try await f.connect(client)
    #expect(selected.appleMailAccountID == "mail-work" && selected.address == "alias@example.org")
    #expect(selected.mode == .local && !selected.automation)
    #expect(selected.imapHost.isEmpty && selected.smtpHost.isEmpty)
    await #expect(throws: StoreError.self) {
        try await client.perform(.connectAppleMailAccount(id: "mail-work", address: "main@example.org"))
    }
    await #expect(throws: StoreError.self) {
        try await client.perform(.connectAppleMailAccount(id: "mail-work", address: "unlisted@example.org"))
    }
    selected.signature = "Synthetic signature"
    try await client.perform(.saveAccount(selected, password: ""))
    try await client.perform(.synchronize)
    let inboxCheck = try #require(client.state.accountSync[selected.id]?.lastInboxCheck)
    var legacy = AccountSettings()
    legacy.name = "Legacy"
    legacy.address = "legacy@example.net"
    // A previous release persisted manual accounts without the optional Mail identifier.
    let oldAccount = AccountMailbox(settings: legacy)
    let legacyData = try JSONEncoder().encode(oldAccount)
    #expect(!String(decoding: legacyData, as: UTF8.self).contains("appleMailAccountID"))
    try await client.repository.put(oldAccount, bucket: "account", key: oldAccount.id)

    let reopened = f.client()
    try await reopened.perform(.start)
    #expect(f.discoveries == 1)
    #expect(reopened.accounts[selected.id]?.settings == selected)
    #expect(reopened.accounts[legacy.id]?.settings == legacy)
    #expect(reopened.state.accountSync[selected.id]?.lastInboxCheck == inboxCheck)
    #expect(reopened.state.accountSync[legacy.id]?.lastInboxCheck == nil)
    f.denyDiscovery = true
    await #expect(throws: AppleMailAutomationError.permissionDenied) {
        try await reopened.perform(.discoverAppleMailAccounts)
    }
    #expect(reopened.state.appleMailAccounts.isEmpty)
    #expect(reopened.accounts[selected.id] != nil)
    try await reopened.perform(.removeAccount(selected.id))
    #expect(reopened.accounts[selected.id] == nil && reopened.accounts[legacy.id] != nil)
    #expect(reopened.state.accountSync[selected.id] == nil)
    #expect(try await reopened.repository.value(Date.self, bucket: "inbox-check", key: selected.id) == nil)
    #expect(f.accountKeychainAccesses.isEmpty)
}

@MainActor @Test
func linkedDraftsStayLocalAndInterruptedSubmissionsNeverResend() async throws {
    let f = LinkedAccountsFixture()
    defer { try? FileManager.default.removeItem(at: f.directory) }
    let client = f.client()
    try await client.perform(.start)
    let account = try await f.connect(client)
    func draft(_ subject: String) -> ComposeDraft {
        var item = ComposeDraft()
        item.accountID = account.id
        item.to = "recipient@example.net"
        item.subject = subject
        item.body = "Synthetic message."
        return item
    }
    var outgoing = draft("Acknowledged")
    outgoing.signature = "Synthetic signature"
    outgoing.originalMessage = OriginalMessage(sender: "sender@example.net", date: Date(timeIntervalSince1970: 123),
                                              body: "First line.\n\n> Older reply.\n> \n3 < 5.")
    try await client.perform(.saveDraft(outgoing))
    try await client.perform(.synchronize)
    #expect(client.syncIssues.isEmpty && client.draftCopies.isEmpty)
    #expect(client.state.drafts.contains(outgoing))

    let restarted = f.client()
    try await restarted.perform(.start)
    #expect(restarted.state.drafts.contains(outgoing))
    let ambiguous = draft("Unacknowledged")
    for (item, expectedPhase) in [(outgoing, OutboxEntry.Phase.done), (ambiguous, .uncertain)] {
        try await restarted.perform(.send(item))
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline &&
              (restarted.entries[item.id]?.phase != expectedPhase || restarted.draining) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(restarted.entries[item.id]?.phase == expectedPhase)
        if item.id == outgoing.id {
            let wire = try #require(await f.mail.lastDraft)
            #expect(wire.text == outgoing.outgoingText)
            #expect(wire.text.hasSuffix("> First line.\n\n> > Older reply.\n\n> 3 < 5."))
        }
    }
    let log = try await restarted.recentDiagnostics()
    #expect(log.contains { $0.event == "Outgoing message" && $0.detail.hasSuffix("Apple Mail · done") })
    #expect(log.contains { $0.event == "Outgoing message" && $0.level == "Error" && $0.detail.hasSuffix("uncertain") })
    #expect(log.allSatisfy { !$0.detail.contains("Acknowledged") && !$0.detail.contains("Synthetic signature") })
    // Crash window after Mail's acceptance was journaled, before the completion event.
    let accepted = draft("Previously accepted")
    let entry = OutboxEntry(draft: accepted, phase: .accepted, note: "")
    let snapshot = try await restarted.outgoing(accepted)
    try await restarted.repository.commit([
        JournalChange(put: entry, bucket: "outbox", key: accepted.id),
        JournalChange(put: snapshot, bucket: "submission", key: accepted.id),
    ])

    let recovered = f.client()
    try await recovered.perform(.start)
    try await recovered.perform(.synchronize)
    #expect(recovered.syncIssues.isEmpty)
    #expect(recovered.entries[accepted.id]?.phase == .done)
    #expect(recovered.entries[outgoing.id]?.phase == .done)
    #expect(recovered.entries[ambiguous.id]?.phase == .uncertain)
    #expect(recovered.state.outbox.map(\.id) == [ambiguous.id])
    #expect(recovered.state.drafts.isEmpty && recovered.draftCopies.isEmpty)
    #expect(await f.mail.submissions == ["Acknowledged", "Unacknowledged"])
    #expect(f.accountKeychainAccesses.isEmpty)
}

@MainActor @Test(arguments: [false, true])
func newsletterUnsubscribeUsesTheLinkedAliasAndRecoversWithoutResending(lostAcknowledgement: Bool) async throws {
    let fixture = LinkedAccountsFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let client = fixture.client()
    try await client.perform(.start)
    let account = try await fixture.connect(client)
    let command = "opaque-" + UUID().uuidString
    await fixture.mail.placeNewsletter(command: command, dropAck: lostAcknowledgement)
    try await client.perform(.synchronize)
    let uuid = try #require(UUID(uuidString: account.id))
    let row = try #require(try await client.repository.page(filter: .account(uuid)).first)
    try await client.perform(.open(row.id))
    #expect(client.state.selected?.unsubscribeAvailable == true)
    try await client.perform(.unsubscribe(row.id))
    try await client.perform(.unsubscribe(row.id))
    let job = try #require(client.state.unsubscribeJobs.first)
    let expectedPhase: OutboxEntry.Phase = lostAcknowledgement ? .uncertain : .done
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline && (client.entries[job.id]?.phase != expectedPhase || client.draining) {
        try await Task.sleep(for: .milliseconds(10))
    }
    var entry = try #require(client.entries[job.id])
    let wire = try #require(await fixture.mail.lastDraft)
    #expect(wire.from == "alias@example.org" && wire.to == ["leave@publisher.example"])
    #expect(wire.subject == command && wire.text == "remove" && wire.cc.isEmpty && wire.bcc.isEmpty && wire.attachmentPaths.isEmpty)
    #expect(entry.phase == expectedPhase)
    #expect(client.state.unsubscribeJobs.map(\.phase) == [lostAcknowledgement ? .needsUser : .requested])
    #expect(client.state.activity.allSatisfy { !($0.title + $0.detail).contains(command) })

    // Reopen at the durable boundary before Apple Mail's response was handled locally.
    entry.phase = lostAcknowledgement ? .submitting : .accepted
    let submission = try await client.outgoing(entry.draft)
    try await client.repository.commit([
        JournalChange(put: entry, bucket: "outbox", key: job.id), JournalChange(put: submission, bucket: "submission", key: job.id),
    ])
    let restarted = fixture.client()
    try await restarted.perform(.start)
    try await restarted.perform(.synchronize)
    try await restarted.perform(.unsubscribe(row.id))
    #expect(restarted.entries[job.id]?.phase == expectedPhase)
    #expect(restarted.state.unsubscribeJobs.map(\.id) == [job.id])
    #expect(restarted.state.unsubscribeJobs.map(\.phase) == [lostAcknowledgement ? .needsUser : .requested])
    #expect(restarted.state.activity.allSatisfy { !($0.title + $0.detail).contains(command) })
    #expect(await fixture.mail.submissions == [command])
    #expect(fixture.accountKeychainAccesses.isEmpty)
}
