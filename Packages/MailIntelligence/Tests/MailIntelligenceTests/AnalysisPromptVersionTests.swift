import XCTest
@testable import MailIntelligence

final class AnalysisPromptVersionTests: XCTestCase {
  func testAccountRevisionUsesBothNormalizedBoundedPromptsAndClearsToDefault() {
    let revision = AnalysisPromptVersion.forAccount(summaryPrompt: "project", replyPrompt: "support")
    XCTAssertEqual(AnalysisPromptVersion.forAccount(summaryPrompt: " \n", replyPrompt: nil), AnalysisPromptVersion.current)
    XCTAssertEqual(revision, AnalysisPromptVersion.forAccount(summaryPrompt: " project\n", replyPrompt: " support "))
    XCTAssertNotEqual(revision, AnalysisPromptVersion.forAccount(summaryPrompt: "changed", replyPrompt: "support"))
    XCTAssertNotEqual(revision, AnalysisPromptVersion.forAccount(summaryPrompt: "project", replyPrompt: "changed"))
    XCTAssertNotEqual(revision, AnalysisPromptVersion.forAccount(summaryPrompt: "support", replyPrompt: "project"))
    let full = String(repeating: "x", count: IntelligenceEngine.basePromptLimit)
    XCTAssertEqual(AnalysisPromptVersion.forAccount(summaryPrompt: full, replyPrompt: nil),
                   AnalysisPromptVersion.forAccount(summaryPrompt: full + "ignored", replyPrompt: nil))
    XCTAssertFalse(revision.contains("project"))
  }
  func testRevisionIsStableAcrossProcessesAndDictionaryOrdering() throws {
    let schema: [String: Any] = ["type": "object", "required": ["risk"]]
    let revision = try AnalysisPromptVersion.revision(
      instructions: "triage", redaction: "mask", receiptCheck: "receipt", schema: schema)
    XCTAssertEqual(revision, AnalysisPromptVersion.policy + "-0346a8c76a1bbe6899516de29b58dd07b5c0d0f82517ec87bd0ebe67e3d0277b")
    XCTAssertEqual(revision, try AnalysisPromptVersion.revision(
      instructions: "triage", redaction: "mask", receiptCheck: "receipt", schema: ["required": ["risk"], "type": "object"]))
  }

  func testEveryTriageInputChangesTheCurrentRevision() throws {
    let instructions = AITask.triage.instructions
    let mask = AITask.redactionInstructions
    let receipt = AITask.receiptCheckInstructions
    let schema = AITask.triage.schema
    func revision(_ triage: String, _ redact: String, _ verify: String, _ format: [String: Any]) throws -> String {
      try AnalysisPromptVersion.revision(instructions: triage, redaction: redact, receiptCheck: verify, schema: format)
    }
    let current = AnalysisPromptVersion.current
    XCTAssertEqual(current, try revision(instructions, mask, receipt, schema))
    XCTAssertNotEqual(current, try revision(instructions + " change", mask, receipt, schema))
    XCTAssertNotEqual(current, try revision(instructions, mask + " change", receipt, schema))
    XCTAssertNotEqual(current, try revision(instructions, mask, receipt + " change", schema))
    XCTAssertNotEqual(current, try revision(instructions, mask, receipt, ["type": "number"]))
  }
}
