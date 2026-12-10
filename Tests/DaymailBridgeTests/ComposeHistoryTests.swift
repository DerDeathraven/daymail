import Foundation
import Testing
@testable import DaymailBridge
import MailTransportKit

@Test
func structuredReplyKeepsBlankLinesAndLiteralAngles() throws {
    let original = OriginalMessage(sender: "Sender", date: Date(timeIntervalSince1970: 123),
        body: "Use <sample> when x > 2.\r\n\r\n>=4\r\n> Earlier words.\r\n> \r\n>> Previous words.")
    var draft = ComposeDraft()
    draft.body = "Agreed."
    draft.signature = "Owner"
    draft.originalMessage = original
    #expect(draft.canReplaceReplyText)
    #expect(original.paragraphs.map(\.depth) == [0, 1, 2])
    #expect(original.paragraphs.map(\.text) == ["Use <sample> when x > 2.\n\n>=4", "Earlier words.\n", "Previous words."])
    let expected = "Agreed.\n\nOwner\n\n\(original.attribution)\n> Use <sample> when x > 2.\n\n> >=4\n> > Earlier words.\n\n> >> Previous words."
    #expect(draft.outgoingText == expected)
    let restored = try JSONDecoder().decode(ComposeDraft.self, from: JSONEncoder().encode(draft))
    #expect(restored == draft)
    #expect(restored.outgoingText == expected)
}

@Test
func htmlOnlyMailQuotesReadableTextWithEmptyParagraphs() throws {
    let source = ["From: sender@example.org", "To: receiver@example.org", "Subject: Receipt",
                  "MIME-Version: 1.0", "Content-Type: text/html; charset=UTF-8", "",
                  "<p>Use &lt;token&gt;</p><p>Second paragraph</p>"].joined(separator: "\r\n")
    let message = try MessageCodec.parse(Data(source.utf8))
    let original = OriginalMessage(sender: message.sender, date: message.date, body: message.text)
    #expect(original.paragraphs.first?.text.contains("Use <token>") == true)
    #expect(original.outgoingText.contains("> Use <token>\n\n> Second paragraph"))
}

@Test
func legacyDraftSplitsOnlyAnIdentifiedOriginalAndSignature() throws {
    let original = OriginalMessage(sender: "Sender", date: Date(timeIntervalSince1970: 123), body: "First\n\n> Older")
    let oldSuffix = "\n\nSignature\n\n\(original.attribution)\n> First\n> \n> > Older"
    let legacyBytes = try JSONSerialization.data(withJSONObject: [
        "id": UUID().uuidString, "accountID": "owner", "subject": "Re: review",
        "to": "sender@example.org", "cc": "", "bcc": "", "attachments": [],
        "body": "My words." + oldSuffix, "inReplyToID": "source"
    ])
    let legacy = try JSONDecoder().decode(ComposeDraft.self, from: legacyBytes)
    #expect(!legacy.canReplaceReplyText)
    var recovered = legacy
    recovered.recoverLegacyReply(original: original, accountSignature: "Signature")
    #expect(recovered.body == "My words.")
    #expect(recovered.originalMessage == original && recovered.signature == "Signature")
    #expect(recovered.canReplaceReplyText)

    var changed = legacy
    changed.body += "\nA note after the quote."
    let editedText = changed.body
    changed.recoverLegacyReply(original: original, accountSignature: "Signature")
    #expect(changed.outgoingText == editedText && !changed.canReplaceReplyText)
    var unknownSignature = legacy
    unknownSignature.recoverLegacyReply(original: original, accountSignature: "")
    #expect(unknownSignature == legacy)
    var imported = legacy
    imported.inReplyToID = nil
    imported.recoverLegacyReply(original: original, accountSignature: "Signature")
    #expect(imported.outgoingText == legacy.body && imported.originalMessage == nil)
}
