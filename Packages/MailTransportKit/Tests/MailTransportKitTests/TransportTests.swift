import Foundation
import Testing
@_spi(Testing) @testable import MailTransportKit

@Test func parsesGermanTextAndPreservesAttachmentBytes() throws {
    let source = """
    From: Jutta <jutta@example.org>
    To: Max <max@example.net>
    Reply-To: office@example.org
    Subject: =?UTF-8?Q?F=C3=A4lligkeit?=
    Message-ID: <invoice-1@example.org>
    Date: Mon, 7 Dec 2026 10:00:00 +0100
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="fixture"

    --fixture
    Content-Type: text/plain; charset=UTF-8
    Content-Transfer-Encoding: quoted-printable

    Bitte =C3=BCberpr=C3=BCfen.
    --fixture
    Content-Type: application/octet-stream
    Content-Disposition: attachment; filename="../../invoice.bin"
    Content-Transfer-Encoding: base64

    AAEC/w==
    --fixture--
    """
    let bytes = Data(source.replacingOccurrences(of: "\n", with: "\r\n").utf8)
    let message = try MessageCodec.parse(bytes)
    #expect(message.raw == bytes)
    #expect(message.text.contains("Bitte überprüfen."))
    #expect(message.subject == "Fälligkeit")
    #expect(message.replyTo == ["office@example.org"])
    #expect(message.attachments.first?.name == "invoice.bin")
    #expect(message.attachments.first?.data == Data([0, 1, 2, 255]))
}

@Test func resolvesInlineImagesFromCachedMIMEWithinTheOwningMessage() throws {
    let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
    let source = """
    From: sender@example.org
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary=outer

    --outer
    Content-Type: multipart/related; boundary=related

    --related
    Content-Type: text/html; charset=utf-8

    <img src="cid:Logo@example.org">
    --related
    Content-Type: image/png
    Content-ID: <Logo@example.org>
    Content-Disposition: inline
    Content-Transfer-Encoding: base64

    \(png)
    --related--
    --outer
    Content-Type: application/octet-stream
    Content-Disposition: attachment; filename=sample.bin
    Content-ID: <binary@example.org>

    Ordinary attachment
    --outer
    Content-Type: message/rfc822
    Content-Disposition: attachment; filename=forward.eml

    From: other@example.org
    MIME-Version: 1.0
    Content-Type: multipart/related; boundary=nested

    --nested
    Content-Type: text/html

    <img src="cid:Logo@example.org"><img src="cid:nested@example.org">
    --nested
    Content-Type: image/png
    Content-ID: <Logo@example.org>

    Wrong logo
    --nested
    Content-Type: image/png
    Content-ID: <nested@example.org>

    Forwarded content
    --nested--
    --outer--
    """
    let message = try MessageCodec.parse(Data(source.replacingOccurrences(of: "\n", with: "\r\n").utf8))
    let cached = try PropertyListEncoder().encode(message)
    var restored = try PropertyListDecoder().decode(RemoteMessage.self, from: cached)
    let expected = try #require(Data(base64Encoded: png))
    #expect(MessageCodec.inlineImages(in: restored) == ["Logo@example.org": expected])
    #expect(restored.attachments.map(\.name) == ["sample.bin", "forward.eml"])
    restored.raw = nil
    #expect(MessageCodec.inlineImages(in: restored).isEmpty)
}

@Test(arguments: ["\r\n", "\n"])
func triagePreservesTheEnvelopeMailboxAndRecoversItsDisplayName(lineEnd: String) throws {
    let address = "dispatch@unrelated.example"
    let source = ["From: =?UTF-8?Q?Paketb=C3=BCro?=", " <\(address)>",
                  "Subject: Parcel notice", "", "Message body."].joined(separator: lineEnd)
    var fetched = try MessageCodec.parse(Data(source.utf8))
    let claimedSender = "Paketbüro <\(address)>"
    let raw = fetched.raw
    // IMAP metadata should carry the display name even before the full message is requested.
    fetched.raw = nil
    #expect(fetched.senderForTriage == claimedSender)

    fetched.raw = raw
    fetched.sender = address
    let cached = try PropertyListEncoder().encode(fetched)
    let restored = try PropertyListDecoder().decode(RemoteMessage.self, from: cached)
    #expect(restored.senderForTriage == claimedSender)

    fetched.sender = "archive@different.example"
    #expect(fetched.senderForTriage == "archive@different.example")
}

@Test(arguments: [false, true])
func appleMailHydrationPreservesTheSenderEvidence(malformed: Bool) async throws {
    let address = "service@unrelated.example"
    let from = malformed ? "Spotify \(address)>" : "Parcel Desk <\(address)>"
    let envelope = malformed ? from : address
    let identity = AppleMailMessageIdentity(messageID: "parcel@example.org", subject: "Parcel",
        sender: envelope, date: Date(timeIntervalSince1970: 1_767_000_123))
    let transport = AppleMailTransport(accountID: "sample", address: "reader@example.org") { request in
        let response: Any
        if request.op == "inventory" {
            response = [3]
        } else {
            let source = "From: \(from)\r\nMessage-ID: <parcel@example.org>\r\n\r\nDelivery details."
            response = [["uid": 3, "subject": identity.subject, "sender": envelope, "timestamp": 1_767_000_123,
                         "read": true, "flagged": false, "messageID": "parcel@example.org", "source": source] as [String: Any]]
        }
        return try JSONSerialization.data(withJSONObject: ["ok": true, "value": response])
    }
    let validity = try await transport.inventory(folder: "INBOX").uidValidity
    let message = try await transport.fetch(folder: "INBOX", uidValidity: validity, uid: 3, includeBody: true, expecting: identity)
    let cached = try PropertyListEncoder().encode(message)
    let reopened = try PropertyListDecoder().decode(RemoteMessage.self, from: cached)
    #expect(reopened.sender == envelope)
    #expect(reopened.senderForTriage == from)
}

@Test func unicodeFolderRoundTrip() throws {
    let name = "Privat & Büro/📮"
    let wire = try MailboxName.encode(name)
    #expect(wire == "Privat &- B&APw-ro/&2D3c7g-")
    #expect(MailboxName.decode(wire) == name)
    #expect(throws: MailTransportError.self) { try MailboxName.encode("INBOX\r\nBAD") }
}

@Test func mailRenderingNeverLoadsExternalContent() {
    #expect(MessageCodec.plainText(from: "<head><style>.x{}</style></head><body><p>Hallo &amp; Hi</p><img src='http://localhost:81/p'><script>bad()</script></body>") == "Hallo & Hi")
}

@Test func outgoingIdentityIsStableAndBlindRecipientsStayPrivate() throws {
    let draft = OutgoingMessage(id: UUID(), from: "sender@example.org", to: ["a@example.org"],
                                bcc: ["private@example.org"], subject: "Re: Test", text: "Hello",
                                inReplyTo: "<p@example.org>", references: ["<p@example.org>"])
    let email = try draft.asEmail()
    let content = email.constructContent()
    #expect(content.contains(draft.messageID))
    #expect(content.contains("In-Reply-To: <p@example.org>"))
    #expect(!content.contains("private@example.org"))
    #expect(email.constructContent(includeBccHeader: true).contains("private@example.org"))
    var injected = draft
    injected.inReplyTo = "<p@example.org>\r\nBcc: other@example.org"
    #expect(throws: MailTransportError.self) { try injected.asEmail() }
}

#if DEBUG
@Test(.enabled(if: ProcessInfo.processInfo.environment["MAIL_FIXTURE_TEST"] == "1"))
func smtpAndIMAPRoundTrip() async throws {
    let address = "reader@example.org"
    let account = TransportAccount(id: UUID(), address: address, username: "reader",
                                  imap: .init(host: "localhost", port: 48143), smtp: .init(host: "localhost", port: 48025))
    let transport = IMAPSMTPTransport(fixture: account, password: "fixture")
    let namedSender = "Parcel Desk <\(address)>"
    let draft = OutgoingMessage(id: UUID(), from: namedSender, to: [address], bcc: ["other@example.org"], subject: "Synthetic " + UUID().uuidString,
                                text: "Please review this fixture.",
                                attachments: [MailFile(name: "sample.bin", mimeType: "application/octet-stream", data: Data([1, 42, 255]))])
    let receipt = try await transport.send(draft)
    #expect(receipt.messageID == draft.messageID)
    let inbox = try #require(try await transport.folders().first(where: { $0.role == "inbox" }))
    let inventory = try await transport.lookup(folder: inbox.name, messageID: draft.messageID)
    let uid = try #require(inventory.uids.first)
    #expect(inventory.uids.count == 1)
    let folder = "Archiv & Büro-" + UUID().uuidString
    try await transport.createFolder(folder)
    #expect(try await transport.folders().contains(where: { $0.name == folder }))
    func fetch(_ body: Bool) async throws -> RemoteMessage {
        let messages = try await transport.fetch(folder: inbox.name, uidValidity: inventory.uidValidity, uids: [uid], includeBody: body)
        return try #require(messages.first)
    }
    let full = try await fetch(true)
    #expect(full.senderForTriage == namedSender)
    #expect(try await fetch(false).senderForTriage == namedSender)
    #expect(full.raw != nil && full.text.contains(draft.text))
    let deliveredHeaders = String(decoding: try #require(full.raw), as: UTF8.self).components(separatedBy: "\r\n\r\n")[0]
    #expect(!deliveredHeaders.lowercased().contains("\nbcc:"))
    #expect(!deliveredHeaders.contains("other@example.org"))
    #expect(full.attachments.first?.data == draft.attachments.first?.data)
    #expect(!(try await fetch(false)).isRead)
    try await transport.setFlags(folder: inbox.name, uidValidity: inventory.uidValidity, uid: uid, isRead: nil, isFlagged: true)
    #expect(try await fetch(false).isFlagged)
    await #expect(throws: MailTransportError.self) {
        try await transport.move(folder: inbox.name, uidValidity: 0, uid: uid, to: folder)
    }
    let search = try await transport.search(folder: inbox.name, text: draft.subject)
    #expect(search.uids.contains(uid))
    let another = OutgoingMessage(id: UUID(), from: address, to: [address], bcc: ["other@example.org"], subject: "A draft", text: "Draft")
    _ = try await transport.append(another, to: folder, isDraft: true)
    // Two outstanding requests must never share a mutable selected mailbox.
    async let incoming = transport.inventory(folder: inbox.name)
    async let archived = transport.inventory(folder: folder)
    let (a, b) = try await (incoming, archived)
    #expect(a.uids.contains(uid))
    #expect(b.uids.count == 1)
    let copy = try await transport.lookup(folder: folder, messageID: another.messageID)
    #expect(copy.uids.count == 1)
    let draftUID = try #require(copy.uids.first)
    let saved = try #require(try await transport.fetch(folder: folder, uidValidity: copy.uidValidity, uids: [draftUID], includeBody: true).first)
    #expect(saved.isDraft == true && saved.bcc == ["other@example.org"])
    #expect(full.isDraft == false && (full.bcc ?? []).isEmpty)
    let moved = try await transport.move(folder: inbox.name, uidValidity: inventory.uidValidity, uid: uid, to: folder)
    let destination = try await transport.lookup(folder: folder, messageID: draft.messageID)
    let movedUID = try #require(destination.uids.first)
    if let moved {
        #expect(moved.uid == movedUID && moved.uidValidity == destination.uidValidity)
    }
    #expect(try await transport.lookup(folder: inbox.name, messageID: draft.messageID).uids.isEmpty)
    await #expect(throws: MailTransportError.self) {
        try await transport.removeDraft(folder: folder, uidValidity: destination.uidValidity, uid: movedUID)
    }
    _ = try await transport.move(folder: folder, uidValidity: destination.uidValidity, uid: movedUID, to: inbox.name)
    #expect(try await transport.lookup(folder: inbox.name, messageID: draft.messageID).uids.count == 1)
    if let draftUID = copy.uids.first {
        try await transport.removeDraft(folder: folder, uidValidity: copy.uidValidity, uid: draftUID)
        #expect(try await transport.lookup(folder: folder, messageID: another.messageID).uids.isEmpty)
    }
    let clock = ContinuousClock()
    let started = clock.now
    try await transport.waitForChanges(folder: inbox.name, timeout: 1)
    #expect(started.duration(to: clock.now) < .seconds(10))

}
#endif

@Test func placeholderFooterRequiresUnlinkedControlsAndASeparateWebLink() {
    let action = #"<a href="https://forms.example.org/start"><b>Take the survey</b></a>"#
    let footer = """
        <a href="#">Impressum</a> | <a href='#'><span>Datenschutz</span></a>
        <a href=" # ">Abmelden</a>
        """
    func signals(_ html: String?) -> [String] {
        RemoteMessage(uid: 1, subject: "Survey", sender: "shop@example.net", date: Date(),
                      text: "Privacy policy | Unsubscribe", htmlBody: html).securitySignals
    }
    for labels in [footer, "<p>Privacy policy | Unsubscribe</p>",
                   "<a>Privacy</a> <a href=''>UNSUBSCRIBE</a>"] {
        #expect(signals(action + labels) == ["footer:placeholders"])
    }
    let image = #"<a href="https://forms.example.org/start"><img alt="Survey"></a>"#
    #expect(signals(image + "<p>Impressum - Datenschutz, Abmelden</p>") == ["footer:placeholders"])
    for html in [footer, action + "<p>Abmelden</p>", action + "<blockquote>" + footer + "</blockquote>",
                 action + footer + "<a href='/settings'><span>Abmelden</span></a>",
                 action + "<!--" + footer + "-->", action + "<div hidden>" + footer + "</div>",
                 action + "<a href='#privacy'>Privacy</a> <a href='mailto:list@example.org'>Unsubscribe</a>",
                 action + "<a href='/legal'>Impressum</a> <a href='https://list.example.org/end'>Abmelden</a>",
                 action + "<p>How to unsubscribe from a newsletter</p><p>Privacy</p>",
                 action + String(repeating: " ", count: 256 * 1024) + footer] {
        #expect(signals(html).isEmpty)
    }
    #expect(signals(nil).isEmpty)
}

@Test func spoofedAuthEvidenceIsIgnoredWithoutProviderTrust() throws {
    let source = """
    From: sender@example.org
    Reply-To: billing@different.example
    Authentication-Results: outside.invalid; dmarc=pass
    Authentication-Results: mx.example.net;
     dmarc=fail header.from=example.org; spf=fail
    Subject: Link
    Content-Type: text/html; charset=UTF-8

    <a href="https://elsewhere.test/signin">https://example.org/signin</a>
    """
    let mail = try MessageCodec.parse(Data(source.utf8))
    #expect(mail.securitySignals == ["link:mismatch", "reply-to:mismatch"])
    #expect(mail.securitySignals(trustingAuthenticationServices: ["mx.example.net"]) ==
            ["dmarc:fail", "link:mismatch", "reply-to:mismatch", "spf:fail"])
}

#if DEBUG
@Test(.enabled(if: ProcessInfo.processInfo.environment["MAIL_FIXTURE_TEST"] == "1"))
func lostSMTPAcknowledgementRequiresReview() async throws {
    let account = TransportAccount(id: UUID(), address: "reader@example.org", username: "reader",
                                  imap: .init(host: "localhost", port: 48143), smtp: .init(host: "localhost", port: 48026))
    let peer = IMAPSMTPTransport(fixture: account, password: "fixture")
    let draft = OutgoingMessage(id: UUID(), from: account.address, to: [account.address],
                                subject: "Accepted without acknowledgement", text: ".\nSecond line")
    do {
        _ = try await peer.send(draft)
        Issue.record("Expected lost acknowledgement")
    } catch MailSubmissionError.uncertain {
        // A durable outbox must never automatically retry this classification.
    }
}
#endif

#if DEBUG
@Test(.enabled(if: ProcessInfo.processInfo.environment["MAIL_FIXTURE_TEST"] == "1"))
func offlineBeforeSubmissionCanRetry() async throws {
    let identity = "reader@example.org"
    let offline = TransportAccount(id: UUID(), address: identity, username: "reader",
        imap: .init(host: "localhost", port: 48143), smtp: .init(host: "localhost", port: 48027))
    let peer = IMAPSMTPTransport(fixture: offline, password: "fixture")
    let draft = OutgoingMessage(id: UUID(), from: identity, to: [identity], subject: "Offline fixture", text: "Offline")
    do {
        _ = try await peer.send(draft)
        Issue.record("Expected an unavailable server")
    } catch MailSubmissionError.temporary {}
    var account = offline
    account.smtp.port = 48025
    let invalid = IMAPSMTPTransport(fixture: account, password: "invalid-fixture-password")
    do {
        _ = try await invalid.send(draft)
        Issue.record("Expected invalid synthetic password to be rejected")
    } catch MailTransportError.authenticationFailed {}
}
#endif

@Test func linkEvidenceOnlyContainsHTTPHostnames() {
    let html = """
    <A href='https://sub.example.org/invoice?client=42'>Invoice</A>
    <a href=http://example.net/pay>unquoted</a>
    <a href="https://owner:secret@different.example.org/">private</a>
    <a href="http://127.0.0.1/status">local</a>
    <a href="mailto:person@example.org">Mail</a>
    <a href="https://server.internal/details">internal</a>
    """
    #expect(SecurityEvidence.linkHosts(in: html) == ["example.net", "sub.example.org"])
}
