import Combine
import Foundation
import MailStore
import Testing
@testable import DaymailBridge
@testable import MailTransportKit

/// Apple Mail assigns its own wire IDs. Only the provider's synchronized Sent
/// copies participate, including a copy sent from the account's old alias.
private actor ConversationMailbox {
    private(set) var bodyRequests = [UInt32]()
    private(set) var flagTarget: UInt32?

    func execute(_ request: AppleMailRequest) throws -> Data {
        func response(_ value: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["ok": true, "value": value])
        }
        let sent = request.folder == "Gesendet"
        let available: [UInt32] = sent ? [2, 4] : [1, 3, 5]
        switch request.op {
        case "folders":
            return try response([["name": "INBOX", "role": "inbox"], ["name": "Gesendet", "role": "sent"]])
        case "checkForNewMail": return try response(true)
        case "inventory": return try response(available)
        case "fetch":
            return try response((request.uids ?? []).filter(available.contains).map { uid -> [String: Any] in
                let sender = sent ? "old-alias@example.net" : "correspondent@example.org"
                let recipient = sent ? "correspondent@example.org" : "owner@example.net"
                let wireID = "<turn-\(uid)@example.org>"
                // The fifth email deliberately reuses both the subject and the participants.
                let references = (2...4).contains(uid) ? ["<turn-\(uid - 1)@example.org>"] : []
                var row: [String: Any] = [
                    "uid": uid, "timestamp": 1_600_000_000 + Int(uid), "sender": sender,
                    "subject": "Contract", "messageID": wireID, "references": references,
                    "to": [recipient], "read": false, "flagged": flagTarget == uid,
                ]
                if request.body == true {
                    bodyRequests.append(uid)
                    let headers = ["From: " + sender, "To: " + recipient, "Subject: Contract", "Message-ID: " + wireID]
                        + references.map { "In-Reply-To: " + $0 }
                    row["source"] = headers.joined(separator: "\r\n") + "\r\n\r\nSynthetic turn \(uid)"
                }
                return row
            })
        case "setFlags":
            flagTarget = request.uid
            return try response(true)
        default: throw AppleMailAutomationError.unsupported
        }
    }
}

@MainActor @Test
func linkedMailboxOpensTheMatchedMessageAndLoadsAnotherTurnWithoutChangingSelection() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let endpoint = ConversationMailbox()
    let client = MailClient(directory: directory)
    client.environment = FixtureCredentials().environment()
    client.environment.makeAppleMailTransport = { account, address in
        AppleMailTransport(accountID: account, address: address) { request in try await endpoint.execute(request) }
    }
    try await client.perform(.start)
    var account = AccountSettings()
    account.address = "owner@example.net"
    account.appleMailAccountID = "synthetic-conversation"
    try await client.storeAccount(account)
    try await client.perform(.synchronize)
    try await client.perform(.list(.inbox, query: "Contract", more: false))
    #expect(client.state.messages.count == 2)
    let match = try #require(client.state.messages.first(where: { $0.conversationCount == 4 }))
    let singleton = try #require(client.state.messages.first(where: { $0.conversationCount == 1 }))
    let requestsAfterSync = await endpoint.bodyRequests
    try await client.perform(.open(match.id))
    let members = client.state.conversation
    try #require(members.count == 4)
    #expect(match.id == members[2].id)
    #expect(members.map(\.isConversationSent) == [false, true, false, true])
    #expect(members.allSatisfy { $0.conversationID == match.conversationID && !$0.isRead })
    let requestsAfterOpen = await endpoint.bodyRequests
    // Sync may have already cached an inbox body. Opening the stack fetches at most its anchor.
    let opened = Array(requestsAfterOpen.dropFirst(requestsAfterSync.count))
    #expect(opened.isEmpty || opened == [3])
    let reply = try await client.conversationMessage(members[1].id, anchorID: match.id)
    let requestsAfterJump = await endpoint.bodyRequests
    let jumped = Array(requestsAfterJump.dropFirst(requestsAfterOpen.count))
    #expect(jumped.isEmpty || jumped == [2])
    #expect(reply.body.contains("Synthetic turn 2") && reply.isConversationSent)
    #expect(reply.folder == "Gesendet" && reply.senderAddress == "old-alias@example.net")
    #expect(client.state.selected?.id == match.id)
    try await client.perform(.flag(reply.id, true))
    #expect(await endpoint.flagTarget == 2)
    #expect(client.state.conversation.filter(\.isFlagged).map(\.id) == [reply.id])
    #expect(client.state.conversation.allSatisfy { !$0.isRead })
    await #expect(throws: CancellationError.self) {
        try await client.conversationMessage(singleton.id, anchorID: match.id)
    }
    try await client.perform(.open(singleton.id))
    await #expect(throws: CancellationError.self) {
        try await client.conversationMessage(reply.id, anchorID: match.id)
    }
}

@MainActor @Test
func readerHeadersShowSavedNotesAndPublishToTheVisibleCopyWithoutLoadingItsBody() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    try await client.perform(.start)
    let account = AccountSettings()
    try await client.storeAccount(account)
    let uuid = try #require(UUID(uuidString: account.id))
    func add(_ uid: UInt32, folder: String, reply: Bool, cached: Bool) async throws -> String {
        let wire = reply ? "<answer@example.test>" : "<question@example.test>"
        let message = RemoteMessage(uid: uid, subject: "Interview", sender: "maya@example.test",
            date: Date(timeIntervalSince1970: Double(uid)), messageID: wire,
            references: reply ? ["<question@example.test>"] : [], text: cached ? "Synthetic content" : "")
        return try await client.cache(message, in: MailLocation(uuid, folder, 1, uid), body: cached, historical: false)
    }
    let question = try await add(1, folder: "INBOX", reply: false, cached: true)
    let firstJob = try #require(try await client.repository.nextMailSummary(now: .now, cachedOnly: true))
    #expect(try await client.repository.finishMailSummary(firstJob, summary: "Maya asked about Friday."))
    let visibleCopy = try await add(2, folder: "INBOX", reply: true, cached: false)
    let cachedCopy = try await add(3, folder: "Archive", reply: true, cached: true)
    try await client.perform(.open(question))
    #expect(client.state.conversation.map(\.id) == [question, visibleCopy])
    #expect(client.state.conversation.map(\.savedMessageSummary) == ["Maya asked about Friday.", nil])
    let job = try #require(try await client.repository.nextMailSummary(now: .now, cachedOnly: true))
    guard case .message(let turn) = job else { Issue.record("Expected a message job"); return }
    #expect(turn.message.id == cachedCopy)
    let note = "Maya confirmed the time."
    #expect(try await client.repository.finishMailSummary(job, summary: note))
    client.publishMessageSummary(note, for: turn.message)
    #expect(client.state.conversation.last?.savedMessageSummary == note)
    try await client.perform(.open(question))
    #expect(client.state.conversation.map(\.savedMessageSummary) == ["Maya asked about Friday.", note])
    #expect(client.state.conversation.allSatisfy { $0.body.isEmpty })
    #expect(try await client.repository.body(visibleCopy) == nil)
    #expect(client.transports.isEmpty)
    var changed = account
    changed.summaryBasePrompt = "Focus on agreed dates."
    try await client.storeAccount(changed)
    #expect(client.state.conversation.allSatisfy { $0.savedMessageSummary == nil })
    #expect(client.state.selected?.savedMessageSummary == nil)
}

@MainActor @Test
func cachedInlineImagesFollowTheirMessageAcrossReaderAndProfile() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment = FixtureCredentials().environment()
    try await client.perform(.start)
    let account = AccountSettings()
    try await client.storeAccount(account)
    let uuid = try #require(UUID(uuidString: account.id))

    // Both messages advertise the same Content-ID. The cache stores only the original MIME bytes.
    func store(_ uid: UInt32, references: [String]) async throws -> String {
        let body = """
        From: Hermes Paketversand <sender@example.org>
        Message-ID: <\(uid)@example.org>
        Subject: Notebook
        List-ID: <notebook.example.org>
        List-Unsubscribe: <mailto:leave@example.org>
        MIME-Version: 1.0
        Content-Type: multipart/related; boundary=resource

        --resource
        Content-Type: text/html

        <p>Turn \(uid)</p><img src="cid:logo@example.org">
        --resource
        Content-Type: image/png
        Content-ID: <logo@example.org>
        Content-Transfer-Encoding: base64

        \(Data([UInt8(uid)]).base64EncodedString())
        --resource--
        """
        var message = try MessageCodec.parse(Data(body.replacingOccurrences(of: "\n", with: "\r\n").utf8), uid: uid)
        message.attachments = [MailFile(name: "turn.txt", mimeType: "text/plain", data: Data(message.text.utf8))]
        message.references = references
        let id = try await client.cache(message, in: MailLocation(uuid, "INBOX", 1, uid), body: false, historical: true)
        // Model a cached body whose local sender check is still pending when the reader opens.
        let row = try await client.required(id)
        return try await client.repository.upsert(row, body: PropertyListEncoder().encode(message), text: message.text)
    }

    let first = try await store(1, references: [])
    let second = try await store(2, references: ["<1@example.org>"])
    try #require(try await client.required(second).needsRiskBackfill)
    var firstBody: ClientState?
    let observer = client.$state.sink { state in
        if firstBody == nil, let selected = state.selected, selected.id == second, !selected.body.isEmpty {
            firstBody = state
        }
    }
    defer { observer.cancel() }
    try await client.perform(.open(second))
    let initial = try #require(firstBody)
    let message = try #require(initial.selected)
    #expect(message.body.contains("Turn 2") && message.htmlBody?.contains("cid:logo@example.org") == true)
    #expect(message.inlineImages == ["logo@example.org": Data([2])])
    let file = try #require(message.attachments.first?.localURL)
    #expect(try Data(contentsOf: file) == Data(message.body.utf8))
    #expect(message.riskBand == .suspicious && message.requiresReview)
    #expect(!message.unsubscribeAvailable && message.unsubscribeListID == nil)
    #expect(!initial.conversation.contains { $0.id == first })
    #expect(client.state.selected?.unsubscribeAvailable == true)
    #expect(client.state.selected?.unsubscribeListID == "notebook.example.org")
    #expect(Set(client.state.conversation.map(\.id)) == [first, second])
    let card = try await client.conversationMessage(first, anchorID: second)
    #expect(card.inlineImages == ["logo@example.org": Data([1])])
    let profile = try await client.profileSource(accountID: account.id, id: first)
    #expect(profile.inlineImages == card.inlineImages)
    #expect(client.state.selected?.id == second)
}

@MainActor @Test
func lateBodyDownloadCannotReplaceTheNextReaderSelection() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let endpoint = ConversationMailbox()
    let requested = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    defer { release.continuation.finish() }
    let client = MailClient(directory: directory)
    client.environment = FixtureCredentials().environment()
    client.environment.makeAppleMailTransport = { account, address in
        AppleMailTransport(accountID: account, address: address) { request in
            if request.op == "fetch", request.body == true {
                requested.continuation.yield(())
                for await _ in release.stream {}
            }
            return try await endpoint.execute(request)
        }
    }
    try await client.perform(.start)
    var account = AccountSettings()
    account.address = "owner@example.net"
    account.appleMailAccountID = "synthetic-conversation"
    try await client.storeAccount(account)
    let uuid = try #require(UUID(uuidString: account.id))
    let validity = try await client.transport(account.id).inventory(folder: "INBOX").uidValidity
    let header = RemoteMessage(uid: 1, subject: "Contract", sender: "correspondent@example.org",
        date: Date(timeIntervalSince1970: 1_600_000_001), messageID: "<turn-1@example.org>")
    let waiting = try await client.cache(header, in: MailLocation(uuid, "INBOX", validity, 1), body: false, historical: true)
    let next = RemoteMessage(uid: 5, subject: "Separate message", sender: "correspondent@example.org",
        date: .now, messageID: "<turn-5@example.org>", text: "Already cached")
    let cached = try await client.cache(next, in: MailLocation(uuid, "INBOX", validity, 5), body: true, historical: true)
    let slow = Task {
        defer { requested.continuation.finish() }
        try await client.perform(.open(waiting))
    }
    var requests = requested.stream.makeAsyncIterator()
    try #require(await requests.next() != nil)
    try await client.perform(.open(cached))
    #expect(client.state.selected?.body == "Already cached")
    var selections = [String?]()
    let observer = client.$state.sink { selections.append($0.selected?.id) }
    defer { observer.cancel() }
    release.continuation.finish()
    try await slow.value
    #expect(await endpoint.bodyRequests == [1])
    #expect(selections.allSatisfy { $0 == cached })
    #expect(client.state.selected?.body == "Already cached")
    #expect(client.state.conversation.map(\.id) == [cached])
}

@MainActor @Test
func unavailableAnchorStillOpensItsCachedConversationAndCanBeRetried() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment = FixtureCredentials().environment()
    // Both window startup and the first mailbox action can arrive during an archive upgrade.
    async let start: Void = client.perform(.start)
    async let inbox: Void = client.perform(.list(.inbox, query: "", more: false))
    _ = try await (start, inbox)
    let account = AccountSettings()
    try await client.storeAccount(account)
    let uuid = try #require(UUID(uuidString: account.id))
    let origin = RemoteMessage(uid: 1, subject: "Schedule", sender: "person@example.org",
        date: Date(timeIntervalSince1970: 100), messageID: "<first@example.org>", text: "First turn")
    let reply = RemoteMessage(uid: 2, subject: "Re: Schedule", sender: "owner@example.net",
        date: Date(timeIntervalSince1970: 200), messageID: "<second@example.net>",
        references: ["<first@example.org>"], text: "Second turn")
    let firstID = try await client.cache(origin, in: MailLocation(uuid, "INBOX", 1, 1), body: true, historical: true)
    let sentLocation = MailLocation(uuid, "Sent", 1, 2)
    let replyID = try await client.cache(reply, in: sentLocation, body: false, historical: true)
    try await client.perform(.open(replyID))
    #expect(client.state.selected?.bodyLoadError != nil)
    #expect(client.state.conversation.map(\.id) == [firstID, replyID])
    let previous = try await client.conversationMessage(firstID, anchorID: replyID)
    #expect(previous.body == "First turn" && !previous.isRead)
    _ = try await client.cache(reply, in: sentLocation, body: true, historical: true)
    let retried = try await client.conversationMessage(replyID, anchorID: replyID)
    #expect(retried.body == "Second turn" && retried.bodyLoadError == nil)
    #expect(client.state.selected?.body == retried.body && client.state.selected?.bodyLoadError == nil)
}
