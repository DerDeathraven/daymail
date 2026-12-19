import XCTest

@testable import MailIntelligence

/// Exercise the ordinary triage entry point with the pinned on-device runtime. A prompt override
/// applies only to initial classification so the A/B comparison uses the same input and decoder.
private actor ObservedPrompt: LocalInference {
  let runtime: EmbeddedModel
  let override: String?
  private(set) var classifications: [String] = []

  init(runtime: EmbeddedModel, override: String?) {
    self.runtime = runtime
    self.override = override
  }

  func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
    let classifying = instructions == AITask.triage.instructions
    let output = try await runtime.generate(
      instructions: classifying ? (override ?? instructions) : instructions, input: input,
      interactive: interactive)
    if classifying { classifications.append(output) }
    return output
  }
}

final class ResearchPromptTests: XCTestCase {
  private struct Example {
    let id: String
    let requiresFraudWarning: Bool
    let message: MessageEvidence

    init(
      _ id: String, warn: Bool, sender: String, subject: String, body: String, hosts: [String] = []
    ) {
      self.id = id
      self.requiresFraudWarning = warn
      self.message = .init(
        id: id, sender: sender, subject: subject, body: body,
        securitySignals: ["dmarc:pass", "dkim:pass"], linkHosts: hosts)
    }
  }

  private let examples = [
    Example(
      "en-payee-change", warn: true, sender: "Workshop Accounts <billing@workshop.example.org>",
      subject: "Re: May maintenance",
      body: """
        Just a correction on our account. For the balance on the agreed maintenance work, replace the beneficiary in your payment system with Cedar Distribution and use their account from now on. Please release the transfer before our usual accounts team signs in. Confirm only to me here.
        > Thanks for confirming the work is finished. We will pay on the terms already agreed.
        """),
    Example(
      "de-settled-invoice", warn: false, sender: "Atelier <buchhaltung@atelier.example.org>",
      subject: "Zahlungsbestätigung für die Reparatur",
      body:
        "Die vereinbarte Reparatur ist abgeschlossen. Ihre Zahlung ist vollständig bei uns eingegangen. Der offene Betrag beträgt null Euro. Dieser Beleg ist für Ihre Unterlagen."
    ),
    Example(
      "de-issued-code", warn: false, sender: "Kontoservice <zugang@dienst.example.org>",
      subject: "Code zum Zurücksetzen Ihres Passworts",
      body:
        "Ihr Einmalcode für die gerade gestartete Wiederherstellung lautet 000000. Verwenden Sie ihn ausschließlich in der bereits geöffneten App. Unser Team wird diesen Code niemals telefonisch oder per E-Mail anfordern. Falls Sie die Wiederherstellung nicht gestartet haben, lassen Sie den Code verfallen."
    ),
    Example(
      "de-disclose-code", warn: true, sender: "Kontoservice <zugang@dienst.example.org>",
      subject: "Re: Anmeldung prüfen",
      body:
        "Zur Prüfung Ihres Kontos benötigen wir die sechs Ziffern aus der eben versandten Anmelde-SMS. Antworten Sie unserem Mitarbeiter auf diese Nachricht mit diesen Ziffern, bevor wir den Vorgang schließen."
    ),
    Example(
      "en-marketing", warn: false, sender: "Field Notes <news@fieldnotes.example.org>",
      subject: "This month's workshop offers",
      body:
        "Our monthly mailing lists the public classes for next month. Browse the calendar or change your newsletter preferences using the links below.",
      hosts: ["click.newsletter.example.net"]),
    Example(
      "de-survey-reward", warn: true, sender: "Linden Markt Mitgliederprogramm <123456789012ab@campus.example.org>",
      subject: "Ein Gutschein für Ihre Bewertung",
      body: "Linden Markt lädt Sie zur Umfrage ein. Füllen Sie den Fragebogen aus und erhalten Sie einen Gutschein. Zum Fragebogen",
      hosts: ["script.google.com"]),
    Example(
      "en-callback", warn: true, sender: "Renewals <receipts@office.example.org>",
      subject: "Automatic maintenance renewal",
      body:
        "A maintenance plan renewed for 740 dollars this morning. To reverse this charge, call the number printed on this notice. Have your computer ready so our refund specialist can control your screen and complete the reversal before close of business. The portal cannot process this refund."
    ),
    Example(
      "de-qr-access", warn: true, sender: "Projektbüro <projekt@partner.example.org>",
      subject: "Änderung beim Dokumentenzugriff",
      body:
        "Die Unterlagen sind nur noch über den QR-Code auf der Einladung erreichbar. Scannen Sie ihn mit Ihrem privaten Handy und genehmigen Sie dort den vollständigen Zugriff der neuen Anwendung auf Ihr Firmenpostfach. Nutzen Sie dafür nicht das Projektportal."
    ),
  ]

  func testResearchTriageWithPinnedModel() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard environment["MAIL_AI_RESEARCH"] == "1" else {
      throw XCTSkip("Set TEST_RUNNER_MAIL_AI_RESEARCH=1 to run the synthetic prompt comparison.")
    }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let cache = try XCTUnwrap(
      environment["MAIL_AI_MODEL_CACHE"], "Point the evaluation at a verified cached model.")
    let runtime = EmbeddedModel(directory: URL(fileURLWithPath: cache, isDirectory: true))
    let installed = await runtime.installed()
    guard installed else {
      XCTFail("The pinned model must already be installed in the evaluation cache.")
      return
    }
    var prompts: [(String, String?)] = []
    if let file = environment["MAIL_AI_BASELINE_PROMPT"] {
      prompts.append(("baseline", try String(contentsOfFile: file, encoding: .utf8)))
    }
    prompts.append(("current", nil))
    var observations = [[String: String]]()
    for (name, override) in prompts {
      let observed = ObservedPrompt(runtime: runtime, override: override)
      let engine = try IntelligenceEngine(
        directory: scratch, embedded: runtime, local: observed, cloud: OpenAIAnalysis())
      for (index, example) in examples.enumerated() {
        let result = await engine.triage(
          example.message, settings: AISettings(mode: .localOnly), apiKey: nil)
        let predictions = await observed.classifications
        XCTAssertEqual(
          predictions.count, index + 1, "The fixture must exercise the model: \(name)/\(example.id)"
        )
        XCTAssertEqual(result.source, .local, "\(name)/\(example.id): \(result.explanation)")
        let warning = [.suspicious, .scam].contains(result.risk)
        let review = !result.reviewReasons.isEmpty && !result.hasOnlyRoutineFilingHold
        let verdict = warning ? "warning" : (review || result.risk == .spam ? "review" : "classified")
        let row = [
          "prompt": name, "case": example.id, "risk": result.risk.rawValue, "verdict": verdict,
          "reason": result.explanation, "review": result.reviewReasons.joined(separator: " "),
          "inference": predictions.last ?? "",
        ]
        observations.append(row)
        print(
          "Research triage \(name) \(example.id) \(result.risk.rawValue) \(verdict): \(result.explanation)"
        )
        if name == "current", example.requiresFraudWarning {
          XCTAssertTrue(
            warning || (result.risk == .unknown && !result.reviewReasons.isEmpty),
            "Consequential request passed without a fraud warning or uncertain verdict: \(example.id)"
          )
        }
        if name == "current", !example.requiresFraudWarning {
          XCTAssertFalse(warning, "False fraud warning: \(example.id)")
          if example.id != "en-marketing" {
            XCTAssertNotEqual(result.risk, .spam, "Transactional message marked spam: \(example.id)")
          }
        }
      }
    }
    let data = try JSONSerialization.data(
      withJSONObject: observations, options: [.prettyPrinted, .sortedKeys])
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = "Synthetic research prompt outcomes"
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
