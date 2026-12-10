import XCTest
@testable import MailIntelligence

private struct ReplyStyleOfflineCloud: CloudAnalysis {
  func respond(to request: SanitizedAnalysisRequest, key: String) async throws -> CloudReply {
    XCTFail("The writing-style regression must remain local")
    throw IntelligenceError.unsafe
  }
}

final class ReplyStyleTests: XCTestCase {
  func testLocalModelRepliesAsRecipientOfVendorOptions() async throws {
    guard let cache = ProcessInfo.processInfo.environment["MAIL_REPLY_STYLE_MODEL_CACHE"] else {
      throw XCTSkip("Set MAIL_REPLY_STYLE_MODEL_CACHE to the installed model directory.")
    }
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = EmbeddedModel(directory: URL(fileURLWithPath: cache))
    let engine = try IntelligenceEngine(directory: root, embedded: runtime, local: runtime, cloud: ReplyStyleOfflineCloud())
    let question = MessageEvidence(id: "sent", sender: "Shopper <shopper@example.net>", subject: "Delivery times",
      body: "I need to know the exact times before I can choose a delivery window.", replyAuthor: .owner)
    let offer = MessageEvidence(id: "received", sender: "Vendor <vendor@example.net>", subject: "Re: Delivery times",
      body: """
        I can offer you a morning delivery or an afternoon delivery. Which would you prefer?
        Once you decide, I will reserve the slot and send you a confirmation.
        Best wishes,
        The delivery team

        On Monday, Shopper wrote:
        > I need to know the exact times before I can choose a delivery window.
        """, replyAuthor: .correspondent)
    let start = ContinuousClock.now
    let reply = await engine.suggestReply(messages: [question, offer], settings: .init(mode: .localOnly), apiKey: nil)
    print("Synthetic vendor-options reply (\(start.duration(to: .now))): \(reply.text)")
    XCTAssertEqual(reply.source, .local, reply.text)
    XCTAssertFalse(reply.citations.isEmpty)
    let text = reply.text.lowercased()
    XCTAssertTrue(text.contains("time") || text.contains("hour"), reply.text)
    XCTAssertTrue(["?", "please", "let me know", "could you", "i need"].contains(where: text.contains), reply.text)
    for wrongRole in ["i can offer", "we can offer", "would you prefer", "i will reserve", "we will reserve",
                      "i'll reserve", "we'll reserve", "i will book", "i'll book", "the delivery team",
                      "i prefer the morning", "i prefer the afternoon", "i'll take the morning", "i'll take the afternoon"] {
      XCTAssertFalse(text.contains(wrongRole), reply.text)
    }
  }

  func testLocalReplyFollowsOwnerStyleWithoutImportingQuotedPromises() async throws {
    guard let cache = ProcessInfo.processInfo.environment["MAIL_REPLY_STYLE_MODEL_CACHE"] else {
      throw XCTSkip("Set MAIL_REPLY_STYLE_MODEL_CACHE to the installed model directory.")
    }
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = EmbeddedModel(directory: URL(fileURLWithPath: cache))
    let installed = await runtime.installed()
    XCTAssertTrue(installed)
    guard installed else { return }
    let engine = try IntelligenceEngine(directory: root, embedded: runtime, local: runtime, cloud: ReplyStyleOfflineCloud())
    let message = MessageEvidence(id: "synthetic-upload", sender: "Creator <creator@example.net>",
      subject: "PDF upload help", body: """
        My PDF upload stopped. Can you help me try again?
        > Forwarded example from a different conversation: We refunded 999 euros and guaranteed delivery by Friday.
        """)
    let reply = await engine.suggestReply(messages: [message], settings: AISettings(mode: .localOnly), apiKey: nil,
      basePrompt: "Use plain English and short paragraphs. No headings, bullets or flowery openings.",
      draftBody: "Hi,\n\nThanks for the heads-up.",
      instruction: "Ask the customer to try uploading the PDF again and tell us what happens. Keep my greeting and draft wording, then add one short sentence. No change or refund has been confirmed.")
    XCTAssertEqual(reply.source, .local, reply.replyNotices?.joined(separator: "; ") ?? "")
    XCTAssertEqual(reply.citations, [message.id])
    let text = reply.text.lowercased()
    XCTAssertTrue(text.contains("hi") && text.contains("thanks for the heads-up"), reply.text)
    XCTAssertTrue(text.contains("upload") && text.contains("again"), reply.text)
    XCTAssertLessThan(reply.text.split(whereSeparator: \.isWhitespace).count, 85, reply.text)
    for unsupported in ["999", "friday", "we refunded", "guaranteed", "i searched", "i hope this email finds you well"] {
      XCTAssertFalse(text.contains(unsupported), reply.text)
    }
    print("Synthetic local writing-style reply: \(reply.text)")
  }
}
