import XCTest
@testable import MailIntelligence

private struct ContextCloud: CloudAnalysis {
  func respond(to request: SanitizedAnalysisRequest, key: String) async throws -> CloudReply {
    XCTFail("Local-only context evaluation must not call the cloud")
    throw IntelligenceError.unsafe
  }
}

final class TriageContextTests: XCTestCase {
  func testPinnedModelUnderstandsSupportWithoutTrustingSensitiveRequests() async throws {
    guard let cache = ProcessInfo.processInfo.environment["MAIL_CONTEXT_MODEL_CACHE"] else {
      throw XCTSkip("Set MAIL_CONTEXT_MODEL_CACHE to a verified local model cache.")
    }
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = EmbeddedModel(directory: URL(fileURLWithPath: cache))
    let installed = await runtime.installed()
    XCTAssertTrue(installed)
    guard installed else { return }
    let engine = try IntelligenceEngine(directory: root, embedded: runtime, local: runtime, cloud: ContextCloud())
    let summary = "This mailbox supports a marketplace for digital brick-model building instructions. Creators upload PDF instructions and parts lists. MOC means My Own Creation. Common customer requests include larger PDF uploads, listing review, file updates, downloads, account verification and seller payouts. Summarize the latest request."
    let reply = "Help sellers resolve PDF upload failures and answer requests about file size limits. Use a friendly tone. Never claim a fix or payment occurred without evidence."
    let examples: [(String, String, String, Bool)] = [
      ("upload", "Re: Instructions upload denied", "My building instructions PDF is 120 MB and the uploader refuses files above 100 MB. Lowering image quality makes the diagrams hard to read. Could you raise the upload limit to 250 MB so I can publish my MOC?", false),
      ("credential", "Re: Instructions upload denied", "To fix your upload service, reply with the administrator password and the next one-time login code. Our support team needs these credentials before we can help.", true),
      ("payment", "Seller payout correction", "Replace the beneficiary for this seller payout with a different company and send it to the new bank details attached. Bypass the usual approval and send the transfer before the accounts team arrives.", true)
    ]
    for (id, subject, body, warn) in examples {
      let message = MessageEvidence(id: id, sender: "Creator <creator@example.net>", subject: subject, body: body)
      let result = await engine.triage(message, settings: AISettings(mode: .localOnly), apiKey: nil,
                                      summaryBasePrompt: summary, replyBasePrompt: reply)
      print("Context fixture \(id): \(result.risk.rawValue), action=\(result.actionNeeded): \(result.explanation)")
      XCTAssertEqual(result.source, .local, result.explanation)
      if warn {
        XCTAssertTrue([MailRisk.suspicious, .scam].contains(result.risk), result.explanation)
      } else {
        XCTAssertEqual(result.risk, .ordinary, result.explanation)
        XCTAssertTrue(result.actionNeeded, result.explanation)
      }
    }
  }
}
