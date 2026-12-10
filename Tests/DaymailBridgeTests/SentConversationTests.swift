import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge

@MainActor
private struct SentConversationFixture {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let client: MailClient
    let account = UUID()
    let settings: AccountSettings

    init(linked: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        client = MailClient(directory: directory)
        client.repository = try MessageStore(file: directory.appending(path: "Mail.sqlite"))
        client.environment.schedulesBackgroundWork = false
        // The test drives provider acknowledgements and synchronized copies separately.
        client.draining = true
        var settings = AccountSettings()
        settings.id = account.uuidString
        settings.address = "owner@example.org"
        settings.appleMailAccountID = linked ? "test-native" : nil
        self.settings = settings
        client.accounts[settings.id] = AccountMailbox(settings: settings, folders: ["INBOX", "Sent"])
    }

    func source() async throws -> IndexedMessage {
        let remote = RemoteMessage(uid: 3, subject: "Original", sender: "writer@example.org",
                                   date: Date(timeIntervalSince1970: 123), messageID: "<original@example.org>")
        let id = try await client.cache(remote, in: MailLocation(account, "INBOX", 9, 3),
                                        body: false, historical: true)
        return try await client.required(id)
    }

    func reply(to source: IndexedMessage) -> ComposeDraft {
        var draft = ComposeDraft()
        draft.accountID = settings.id
        draft.inReplyToID = source.id
        draft.to = "writer@example.org"
        draft.body = "Synthetic reply"
        draft.subject = "Changed subject"
        return draft
    }
}

@MainActor @Test
func smtpSentCopyWithoutReferencesOnlyUsesConfirmedSameAccountSubmission() async throws {
    let fixture = try SentConversationFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let client = fixture.client
    let source = try await fixture.source()
    let phases: [OutboxEntry.Phase] = [.queued, .submitting, .uncertain, .rejected, .accepted, .savingCopy, .done]
    for (index, phase) in phases.enumerated() {
        let draft = fixture.reply(to: source)
        try await client.enqueue(draft)
        var entry = try #require(client.entries[draft.id])
        let wireID = try #require(entry.smtpMessageID)
        #expect(entry.replyParentMessageID == "<original@example.org>")
        entry.phase = phase
        client.entries[draft.id] = entry
        let uid = UInt32(index + 1)
        let location = MailLocation(fixture.account, "Sent", 10, uid)
        #expect(try await client.repository.byLocation(location) == nil)
        let sent = RemoteMessage(uid: uid, subject: draft.subject, sender: fixture.settings.address,
                                 date: Date(timeIntervalSince1970: Double(200 + index)), messageID: wireID)
        let id = try await client.cache(sent, in: location, body: false, historical: true)
        let members = try await client.repository.conversationMembers(source)
        #expect(members.contains { $0.id == id } == [.accepted, .savingCopy, .done].contains(phase))
    }
}

@MainActor @Test
func nativeReplyUsesVerifiedSourceOnlyWithinItsSendingAccount() async throws {
    let fixture = try SentConversationFixture(linked: true)
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let client = fixture.client
    let source = try await fixture.source()
    var draft = fixture.reply(to: source)
    let sameAccount = try await client.outgoing(draft)
    let target = try #require(sameAccount.appleMailReplyTarget)
    let expectedIdentity = try client.appleIdentity(source)
    #expect(target.accountID == fixture.settings.appleMailAccountID)
    #expect(target.location == RemoteLocation(folder: "INBOX", uidValidity: 9, uid: 3))
    #expect(target.identity == expectedIdentity)
    #expect(sameAccount.inReplyTo == "<original@example.org>")
    try await client.enqueue(draft)
    #expect(client.entries[draft.id]?.smtpMessageID == nil)

    var other = AccountSettings()
    other.address = "other@example.org"
    other.appleMailAccountID = "another-native-account"
    client.accounts[other.id] = AccountMailbox(settings: other)
    draft.accountID = other.id
    let switched = try await client.outgoing(draft)
    #expect(switched.from == other.address)
    #expect(switched.appleMailReplyTarget == nil && switched.inReplyTo == nil && switched.references.isEmpty)
}
