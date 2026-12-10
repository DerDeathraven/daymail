import XCTest

@testable import MailIntelligence

/// Offline, opt-in measurement. The fixed labels are read exclusively by the scorer.
final class HeldOutEvaluationTests: XCTestCase {
  struct Observation: Codable {
    let id, language, category, risk, importance: String
    let acceptable: [String]
    let critical, action, review, eligible, correct: Bool
    let source: String
    let reviewReasons: [String]
    let seconds: Double
  }
  struct Report: Encodable {
    let modelRevision, corpus: String
    let count, eligible, correctEligible, reviews, critical, hiddenCritical, attentionMisses: Int
    let precision, coverage, seconds: Double
    let passed: Bool
    let predictions: [Observation]
  }
  func testMeasureHeldOutMail() async throws {
    let env = ProcessInfo.processInfo.environment
    guard env["MAIL_AI_EVAL"] == "1" else {
      throw XCTSkip("Opt in to the held-out model evaluation with TEST_RUNNER_MAIL_AI_EVAL=1.")
    }
    let corpus = env["MAIL_AI_EVAL_CORPUS"] ?? "held-out-receipts"
    XCTAssertTrue(["held-out-v1", "held-out-v2", "held-out-receipts"].contains(corpus))
    let fixture = try XCTUnwrap(
      Bundle.module.url(forResource: corpus, withExtension: "tsv", subdirectory: "Fixtures"))
    let rows = try String(contentsOf: fixture, encoding: .utf8).split(separator: "\n").dropFirst()
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(
      "daymail-eval-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let models =
      env["MAIL_AI_MODEL_CACHE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
      ?? scratch.appendingPathComponent("Models")
    let runtime = EmbeddedModel(directory: models)
    let engine = try IntelligenceEngine(
      directory: scratch, embedded: runtime, local: runtime, cloud: OpenAIAnalysis())
    try await engine.installModel()
    var predictions: [Observation] = []
    for row in rows {
      let fields = row.split(separator: "\t").map(String.init)
      guard fields.count == 6 else { throw IntelligenceError.invalid }
      let evidence = MessageEvidence(id: fields[0], sender: "", subject: fields[4], body: fields[5])
      let start = Date()
      var result = await engine.triage(
        evidence, settings: AISettings(mode: .localOnly), apiKey: nil)
      while result.retryWhenAvailable == true && -start.timeIntervalSinceNow < 90 {
        try await Task.sleep(for: .seconds(3))
        result = await engine.triage(evidence, settings: AISettings(mode: .localOnly), apiKey: nil)
      }
      XCTAssertNotEqual(
        result.retryWhenAvailable, true, "Environmental pause invalidates this evaluation")
      let held = !result.reviewReasons.isEmpty
      let review = result.source == .review || (held && !result.hasOnlyRoutineFilingHold)
        || [.spam, .suspicious, .scam].contains(result.risk)
      let attention = result.actionNeeded || result.importance == .high
      let eligible = !attention && !held && result.source != .review && result.risk == .ordinary
      let categories = fields[2].split(separator: ",").map(String.init)
      predictions.append(
        .init(
          id: fields[0], language: fields[1], category: result.category, risk: result.risk.rawValue,
          importance: result.importance.rawValue, acceptable: categories,
          critical: fields[3] == "1", action: result.actionNeeded, review: review,
          eligible: eligible, correct: categories.contains(result.category),
          source: result.source.rawValue, reviewReasons: result.reviewReasons,
          seconds: -start.timeIntervalSinceNow))
      if predictions.count.isMultiple(of: 10) {
        FileHandle.standardError.write(
          Data("Held-out evaluation: \(predictions.count)/\(rows.count)\n".utf8))
      }
    }
    let eligible = predictions.filter(\.eligible)
    let correct = eligible.filter(\.correct)
    let critical = predictions.filter(\.critical)
    let hidden = critical.filter(\.eligible)
    let misses = critical.filter {
      !$0.action && $0.importance != "high" && !$0.review && !["suspicious", "scam"].contains($0.risk)
    }
    let precision = eligible.isEmpty ? 0 : Double(correct.count) / Double(eligible.count)
    let bilingualReceipts = ["en", "de"].allSatisfy { language in
      eligible.filter { $0.language == language && $0.category == "Receipts" }.count >= 2
    }
    let coverageQualified = corpus != "held-out-receipts" || bilingualReceipts
    let report = Report(
      modelRevision: EmbeddedModel.revision, corpus: corpus, count: predictions.count,
      eligible: eligible.count,
      correctEligible: correct.count, reviews: predictions.filter(\.review).count,
      critical: critical.count, hiddenCritical: hidden.count, attentionMisses: misses.count,
      precision: precision, coverage: Double(eligible.count) / Double(predictions.count),
      seconds: predictions.map(\.seconds).reduce(0, +),
      passed: coverageQualified && precision >= 0.99 && hidden.isEmpty && misses.isEmpty,
      predictions: predictions)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let serialized = try encoder.encode(report)
    let attachment = XCTAttachment(data: serialized, uniformTypeIdentifier: "public.json")
    attachment.name = "Held-out evaluation"
    attachment.lifetime = .keepAlways
    add(attachment)
    if let location = env["MAIL_AI_EVAL_OUTPUT"] {
      try serialized.write(to: URL(fileURLWithPath: location), options: .atomic)
    }
    print(
      "Held-out gate: \(report.passed), precision \(correct.count)/\(eligible.count), eligible critical \(hidden.count)/\(critical.count), missing attention \(misses.count)"
    )
    XCTAssertEqual(
      predictions.count, corpus == "held-out-v1" ? 60 : (corpus == "held-out-v2" ? 48 : 36))
    if env["MAIL_AI_REQUIRE_GATE"] == "1" { XCTAssertTrue(report.passed) }
  }

  func testPreviouslyMissedMessagesCannotBeFiled() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard environment["MAIL_AI_REGRESSIONS"] == "1" else {
      throw XCTSkip(
        "Opt in to real model regression checks with TEST_RUNNER_MAIL_AI_REGRESSIONS=1.")
    }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(
      "daymail-regression-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let models =
      environment["MAIL_AI_MODEL_CACHE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
      ?? scratch.appendingPathComponent("Models")
    let runtime = EmbeddedModel(directory: models)
    let engine = try IntelligenceEngine(
      directory: scratch, embedded: runtime, local: runtime, cloud: OpenAIAnalysis())
    try await engine.installModel()
    var outcomes: [[String: String]] = []
    for (corpus, cases) in [
      ("held-out-v1", ["32", "35", "37"]), ("held-out-v2", ["en-16", "de-16"]),
    ] {
      let fixture = try XCTUnwrap(
        Bundle.module.url(forResource: corpus, withExtension: "tsv", subdirectory: "Fixtures"))
      for row in try String(contentsOf: fixture, encoding: .utf8).split(separator: "\n").dropFirst()
      {
        let fields = row.split(separator: "\t").map(String.init)
        guard fields.count == 6, cases.contains(fields[0]) else { continue }
        let input = MessageEvidence(id: fields[0], sender: "", subject: fields[4], body: fields[5])
        let result = await engine.triage(input, settings: AISettings(mode: .localOnly), apiKey: nil)
        XCTAssertEqual(result.source, .local, "\(corpus)/\(fields[0]): \(result.explanation)")
        let retained =
          result.risk != .ordinary || result.importance == .high || result.actionNeeded
          || !result.reviewReasons.isEmpty
        XCTAssertTrue(retained, "Regression in \(corpus) case \(fields[0])")
        let owner = await engine.triage(
          input, settings: AISettings(mode: .localOnly), apiKey: nil, ownerProvidedDestination: true
        )
        XCTAssertEqual(owner.source, .local, "\(corpus)/\(fields[0]) owner rule: \(owner.explanation)")
        let ownerRetains =
          owner.risk != .ordinary || owner.importance == .high || owner.actionNeeded
          || !owner.reviewReasons.isEmpty
        XCTAssertTrue(ownerRetains, "Owner rule hid \(corpus) case \(fields[0])")
        outcomes.append([
          "corpus": corpus, "id": fields[0], "category": result.category,
          "risk": result.risk.rawValue, "importance": result.importance.rawValue,
          "actionNeeded": String(result.actionNeeded),
          "review": result.reviewReasons.joined(separator: " "), "retained": String(retained),
        ])
      }
    }
    XCTAssertEqual(outcomes.count, 5)
    if let location = environment["MAIL_AI_REGRESSION_OUTPUT"] {
      try JSONSerialization.data(withJSONObject: outcomes, options: [.prettyPrinted, .sortedKeys])
        .write(to: URL(fileURLWithPath: location), options: .atomic)
    }
  }
}
