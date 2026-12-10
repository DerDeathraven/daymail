import Foundation
import Testing
@testable import MailTransportKit

private func answer(_ value: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["ok": true, "value": value])
}

private let sampleDate = Date(timeIntervalSince1970: 1_767_000_123)
private let sampleIdentity = AppleMailMessageIdentity(messageID: "<hello@example.org>", subject: "Digest",
                                                      sender: "Library <digest@example.org>", date: sampleDate)

@Test func appleMailDiscoveryReturnsAccountsAndHandlesDeniedPermission() async throws {
    let accounts = try await AppleMailTransport.discoverAccounts { request in
        #expect(request.op == "accounts" && request.accountID == nil)
        return try answer([["id": "test-provider-id", "name": "Personal", "addresses": ["reader@example.org"]]])
    }
    #expect(accounts == [AppleMailAccount(id: "test-provider-id", name: "Personal", addresses: ["reader@example.org"])])
    await #expect(throws: AppleMailAutomationError.permissionDenied) {
        try await AppleMailTransport.discoverAccounts { _ in
            Data(#"{"ok":false,"code":"denied","message":"private data is never displayed"}"#.utf8)
        }
    }
}

@Test func explicitMailCheckUsesOnlyTheLinkedAccount() async throws {
    let transport = AppleMailTransport(accountID: "one", address: "reader@example.org") { request in
        #expect(request.op == "checkForNewMail" && request.accountID == "one" && request.folder == nil)
        return try answer(true)
    }
    try await transport.requestNewMail()
    let denied = AppleMailTransport(accountID: "two", address: "reader@example.org") { _ in
        Data(#"{"ok":false,"code":"denied"}"#.utf8)
    }
    await #expect(throws: AppleMailAutomationError.permissionDenied) { try await denied.requestNewMail() }
}

@Test func appleMailMutationsRequireTheOriginalEnvelopeAndAccountScope() async throws {
    let transport = AppleMailTransport(accountID: "one", address: "reader@example.org") { request in
        #expect(request.accountID == "one")
        if request.op == "inventory" { return try answer([48]) }
        #expect(request.folder == "INBOX" && request.uid == 48)
        #expect(request.expected == sampleIdentity)
        switch request.op {
        case "move":
            #expect(request.destination == "Reading")
            return try answer(63)
        case "setFlags":
            #expect(request.read == false && request.flagged == true)
            return try answer(true)
        default:
            Issue.record("Unexpected operation")
            return try answer(false)
        }
    }
    let validity = try await transport.inventory(folder: "INBOX").uidValidity
    let dest = try await transport.inventory(folder: "Reading").uidValidity
    let other = AppleMailTransport(accountID: "two", address: "reader@example.org") { _ in try answer([48]) }
    #expect(try await other.inventory(folder: "INBOX").uidValidity != validity)
    await #expect(throws: MailTransportError.self) {
        try await transport.setFlags(folder: "INBOX", uidValidity: validity, uid: 48, isRead: false, isFlagged: true)
    }
    await #expect(throws: MailTransportError.self) {
        try await transport.move(folder: "INBOX", uidValidity: dest, uid: 48, to: "Reading", expecting: sampleIdentity)
    }
    await #expect(throws: MailTransportError.self) {
        let missingID = AppleMailMessageIdentity(messageID: nil, subject: "Digest", sender: "sender", date: sampleDate)
        try await transport.move(folder: "INBOX", uidValidity: validity, uid: 48, to: "Reading", expecting: missingID)
    }
    try await transport.setFlags(folder: "INBOX", uidValidity: validity, uid: 48, isRead: false,
                                 isFlagged: true, expecting: sampleIdentity)
    #expect(try await transport.move(folder: "INBOX", uidValidity: validity, uid: 48, to: "Reading",
                                     expecting: sampleIdentity) == RemoteLocation(folder: "Reading", uidValidity: dest, uid: 63))
}

@Test func appleMailHydratesMIMEAndRejectsAReusedMessageID() async throws {
    let transport = AppleMailTransport(accountID: "test", address: "reader@example.org") { request in
        if request.op == "inventory" { return try answer([48]) }
        #expect(request.body == true && request.uids == [48])
        let source = "From: digest@example.org\r\nTo: reader@example.org\r\nSubject: Digest\r\nMessage-ID: <hello@example.org>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nLocal test content."
        return try answer([["uid": 48, "subject": "Digest", "sender": sampleIdentity.sender, "read": false,
                            "flagged": true, "timestamp": sampleDate.timeIntervalSince1970, "source": source,
                            "messageID": "hello@example.org", "content": "fallback"] as [String: Any]])
    }
    let validity = try await transport.inventory(folder: "INBOX").uidValidity
    let result = try await transport.fetch(folder: "INBOX", uidValidity: validity, uid: 48,
                                           includeBody: true, expecting: sampleIdentity)
    #expect(result.text.contains("Local test content.") && result.bodyIssue == nil)
    #expect(result.sender == sampleIdentity.sender && result.to == ["reader@example.org"] && result.isFlagged)
    await #expect(throws: MailTransportError.self) {
        let replaced = AppleMailMessageIdentity(messageID: "else@example.org", subject: sampleIdentity.subject,
                                                sender: sampleIdentity.sender, date: sampleDate)
        try await transport.fetch(folder: "INBOX", uidValidity: validity, uid: 48, includeBody: true, expecting: replaced)
    }
}

@Test func appleMailSubmissionScopesIdentityAndClassifiesLostAcknowledgements() async throws {
    let draft = OutgoingMessage(id: UUID(), from: "reader@example.org", to: ["other@example.net"],
                                bcc: ["bcc@example.net"], subject: "Hello", text: "Synthetic.",
                                attachments: [MailFile(name: "../hello.txt", mimeType: "text/plain", data: Data("sample".utf8))])
    let transport = AppleMailTransport(accountID: "test", address: draft.from) { request in
        #expect(request.accountID == "test" && request.draft?.bcc == ["bcc@example.net"])
        let path = try #require(request.draft?.attachmentPaths.first)
        let file = URL(fileURLWithPath: path)
        #expect(file.lastPathComponent == "hello.txt")
        #expect(try Data(contentsOf: file) == Data("sample".utf8))
        return try answer(true)
    }
    #expect(try await transport.send(draft).messageID == draft.messageID)
    for (response, expected) in [("unavailable", MailSubmissionError.temporary), ("invalid", .rejected),
                                 ("uncertain", .uncertain)] {
        let client = AppleMailTransport(accountID: "test", address: draft.from) { _ in
            try JSONSerialization.data(withJSONObject: ["ok": false, "code": response])
        }
        await #expect(throws: expected) { try await client.send(draft) }
    }
    let broken = AppleMailTransport(accountID: "test", address: draft.from) { _ in Data("bad reply".utf8) }
    await #expect(throws: MailSubmissionError.uncertain) { try await broken.send(draft) }
    let wrong = AppleMailTransport(accountID: "test", address: "wrong@example.org") { _ in
        Issue.record("Mismatched identities must be rejected before submission")
        return try answer(true)
    }
    await #expect(throws: MailTransportError.self) { try await wrong.send(draft) }
}

@Test func linkedReplyKeepsVerifiedOriginalThroughQueueAndReadsThreadHeadersWithoutBody() async throws {
    let references = ["<root@example.org>", "<parent@example.org>"]
    let transport = AppleMailTransport(accountID: "test", address: "reader@example.org") { request in
        #expect(request.accountID == "test" && request.folder == "INBOX")
        switch request.op {
        case "inventory": return try answer([48])
        case "send":
            #expect(request.expected == sampleIdentity && request.uid == 48)
            return try answer(true)
        default:
            #expect(request.op == "fetch" && request.body == false)
            return try answer([["uid": 48, "subject": "Digest", "sender": sampleIdentity.sender, "read": false,
                                "flagged": false, "timestamp": sampleDate.timeIntervalSince1970,
                                "messageID": "hello@example.org", "references": references] as [String: Any]])
        }
    }
    let validity = try await transport.inventory(folder: "INBOX").uidValidity
    let header = try await transport.fetch(folder: "INBOX", uidValidity: validity, uid: 48,
                                            includeBody: false, expecting: sampleIdentity)
    #expect(header.references == references && header.raw == nil)
    var draft = OutgoingMessage(id: UUID(), from: "reader@example.org", to: ["other@example.net"],
                                subject: "Re: Digest", text: "Edited reply", inReplyTo: header.messageID)
    let legacy = try JSONDecoder().decode(OutgoingMessage.self, from: JSONEncoder().encode(draft))
    #expect(legacy.appleMailReplyTarget == nil)
    let target = RemoteLocation(folder: "INBOX", uidValidity: validity, uid: 48)
    draft.appleMailReplyTarget = AppleMailReplyTarget(accountID: "test", location: target, identity: sampleIdentity)
    let queued = try JSONDecoder().decode(OutgoingMessage.self, from: JSONEncoder().encode(draft))
    #expect(try await transport.send(queued).messageID == draft.messageID)
    let other = AppleMailTransport(accountID: "other", address: draft.from) { _ in
        Issue.record("An original from another account must never reach the submission script")
        return try answer(false)
    }
    await #expect(throws: MailTransportError.self) { try await other.send(queued) }
}

@Test func staticAppleScriptReceivesRequestOnlyThroughStandardInput() async throws {
    let script = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".js")
    defer { try? FileManager.default.removeItem(at: script) }
    let source = """
    ObjC.import('Foundation');
    function run(argv) {
        const data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
        const text = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding));
        return JSON.stringify([argv.length, JSON.parse(text).text.length]);
    }
    """
    try source.write(to: script, atomically: true, encoding: .utf8)
    let text = String(repeating: "'\\;() ", count: 40_000)
    let input = try JSONSerialization.data(withJSONObject: ["text": text])
    let data = try await AppleMailScript.execute(script: script, input: input, responseLimit: 256)
    #expect(try JSONDecoder().decode([Int].self, from: data) == [0, text.count])
    await #expect(throws: AppleMailAutomationError.sizeLimit) {
        try await AppleMailScript.execute(script: script, input: input, responseLimit: 2)
    }
}
