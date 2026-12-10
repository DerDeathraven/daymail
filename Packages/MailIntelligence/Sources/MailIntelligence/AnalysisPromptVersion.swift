import CryptoKit
import Foundation

public enum AnalysisPromptVersion {
  // Bump the prefix for a semantic change in triage policy that is outside these instructions and schema.
  static let policy = "triage-v2"

  public static let current = try! revision(
    instructions: AITask.triage.instructions, redaction: AITask.redactionInstructions,
    receiptCheck: AITask.receiptCheckInstructions, schema: AITask.triage.schema)

  /// Fingerprint the same bounded context sent to inference; empty legacy accounts keep the base revision.
  public static func forAccount(summaryPrompt: String?, replyPrompt: String?) -> String {
    guard let context = accountContext(summaryPrompt: summaryPrompt, replyPrompt: replyPrompt) else { return current }
    let bytes = Data((current + "\n" + context).utf8)
    return current + "-context-" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  static func accountContext(summaryPrompt: String?, replyPrompt: String?) -> String? {
    let parts = [("Summary background", summaryPrompt), ("Reply background", replyPrompt)].compactMap { label, prompt -> String? in
      let text = String((prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(IntelligenceEngine.basePromptLimit))
      return text.isEmpty ? nil : label + ":\n" + text
    }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
  }

  static func revision(instructions: String, redaction: String, receiptCheck: String,
                       schema: [String: Any]) throws -> String {
    let parts: [String: Any] = [
      "instructions": instructions, "redaction": redaction, "receiptCheck": receiptCheck, "schema": schema,
    ]
    let bytes = try JSONSerialization.data(withJSONObject: parts, options: [.sortedKeys, .withoutEscapingSlashes])
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return policy + "-" + digest
  }
}
