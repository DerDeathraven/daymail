import XCTest

@testable import MailIntelligence

final class SmartTagPolicyTests: XCTestCase {
  private func result(_ category: String = "Other", importance: MailImportance = .normal)
    -> TriageResult
  {
    .init(
      version: 1, risk: .ordinary, importance: importance, actionNeeded: false,
      category: category, explanation: "Synthetic assessment.", reviewReasons: [], source: .local,
      processingComplete: true)
  }

  private func mail(
    _ subject: String, _ body: String, incomplete: Bool = false, signals: [String] = [],
    listHeaders: Bool = false
  ) -> MessageEvidence {
    .init(
      id: "fixture", sender: "Example <post@example.org>", subject: subject, body: body,
      incomplete: incomplete, securitySignals: signals, hasMailingListHeaders: listHeaders)
  }

  func testOrderAndDeliveryCanOverlapWithoutImplyingPersonalImportance() {
    let store = mail("Order confirmation", "Your order has shipped and will arrive on Tuesday.")
    XCTAssertEqual(
      SmartTagPolicy.tags(for: result("Receipts"), message: store), ["shopping", "delivery"])
    let german = mail(
      "Ihre Bestellung", "Ihre Bestellung ist unterwegs. Vielen Dank für Ihren Einkauf.")
    XCTAssertEqual(
      SmartTagPolicy.tags(for: result("Other", importance: .high), message: german),
      ["important", "shopping", "delivery"])
    let carrier = mail("Status", "Ihre Sendung wurde heute zugestellt.")
    XCTAssertEqual(SmartTagPolicy.tags(for: result(), message: carrier), ["delivery"])
    let delivery = mail("Ankündigung", "Ihre Lieferung ist unterwegs.")
    XCTAssertEqual(SmartTagPolicy.tags(for: result(), message: delivery), ["delivery"])
    let purchase = mail("Kaufbeleg", "Danke für Ihre Bestellung im digitalen Musikarchiv.")
    XCTAssertEqual(SmartTagPolicy.tags(for: result("Receipts"), message: purchase), ["shopping"])
  }

  func testNewsletterRequiresSubstantiveEvidenceAndImportantUsesPersonalPriority() {
    let english = mail(
      "Workshop dates", "Our monthly mailing covers the new studio and classes for children.")
    XCTAssertEqual(
      SmartTagPolicy.tags(for: result("Newsletters"), message: english), ["newsletter"])
    let german = mail(
      "Unser Rundbrief", "In dieser Ausgabe berichten wir über die nächste Mitgliederversammlung.")
    XCTAssertEqual(
      SmartTagPolicy.tags(for: result("Other", importance: .high), message: german),
      ["newsletter", "important"])
    let footer = mail(
      "Planning meeting",
      "The room has changed to the annexe.\n-- \nSubscribe to our weekly newsletter.")
    XCTAssertEqual(SmartTagPolicy.tags(for: result("Newsletters"), message: footer), [])
    let bill = mail("Payment confirmation", "Your deposit from last month has been received.")
    XCTAssertEqual(SmartTagPolicy.tags(for: result("Receipts"), message: bill), [])
    let draft = mail("Newsletter draft", "Please proofread this week's newsletter before tomorrow.")
    XCTAssertEqual(SmartTagPolicy.tags(for: result("Newsletters"), message: draft), [])
    let agenda = mail(
      "Meeting at noon", "Please bring the slide deck for the project delivery discussion.")
    XCTAssertEqual(
      SmartTagPolicy.tags(for: result("Work", importance: .high), message: agenda), ["important"])
    let release = mail(
      "Release delivery", "The software package has been delivered to the package registry.")
    XCTAssertEqual(SmartTagPolicy.tags(for: result("Work"), message: release), [])
  }

  func testQuotesAndForwardedContentCannotSupplyIncomingEvidence() {
    for stale in [
      mail(
        "Re: Order confirmation",
        "I will call after the meeting.\nOn Monday someone wrote:\nYour order has shipped."),
      mail("WG: Versandbestätigung", "Ihr Paket ist unterwegs."),
      mail("Status", "Der nächste Termin steht.\n> Ihre Bestellung wurde zugestellt."),
    ] {
      XCTAssertEqual(SmartTagPolicy.tags(for: result("Work"), message: stale), [])
    }
    let fresh = mail(
      "Re: Order inquiry", "Your parcel is out for delivery.\n> The last shipment was late.")
    XCTAssertEqual(SmartTagPolicy.tags(for: result(), message: fresh), ["delivery"])
  }

  func testPublicationCanUseAnEditionOrMailingListEvidence() {
    let eligible = result("Newsletters")
    let updates = "Three exhibitions are opening next month."
    for issue in [
      mail("A year in review", updates),
      mail("", "Our weekly mailing covers upcoming gallery events."),
      mail("Unser Jahresrückblick", updates),
      mail("New shows this spring", updates, listHeaders: true),
      mail("Gallery picks", updates + "\nPrivacy | Unsubscribe"),
      mail("Unser Programm", updates + "\nVom Newsletter abmelden"),
    ] {
      XCTAssertEqual(SmartTagPolicy.tags(for: eligible, message: issue), ["newsletter"])
    }
    for ordinary in [
      mail("Meeting tonight", updates + "\nSubscribe to our newsletter."),
      mail("Re: Gallery picks", updates + "\nUnsubscribe", listHeaders: true),
      mail("Schedule", "Thanks!\nOn Monday someone wrote:\nUnsubscribe"),
      mail("Confirm your subscription", "Confirm the address.", listHeaders: true),
      mail("One more step", "Please confirm your subscription.", listHeaders: true),
      mail("Payment confirmation", "Your deposit arrived.", listHeaders: true),
      mail("Thank you", "We have received your payment.", listHeaders: true),
    ] {
      XCTAssertTrue(SmartTagPolicy.tags(for: eligible, message: ordinary).isEmpty)
    }
    let transaction = mail("Your purchase", "Your order has shipped.", listHeaders: true)
    XCTAssertEqual(SmartTagPolicy.tags(for: eligible, message: transaction), ["shopping", "delivery"])
    let sharedList = mail("Team update", updates, listHeaders: true)
    XCTAssertTrue(SmartTagPolicy.tags(for: result("Work"), message: sharedList).isEmpty)
    let meeting = mail("Briefing", "The year in review concludes this meeting.")
    XCTAssertTrue(SmartTagPolicy.tags(for: result("Work"), message: meeting).isEmpty)
    let unsafe = mail("Gallery picks", updates, signals: ["dmarc:fail"], listHeaders: true)
    XCTAssertTrue(SmartTagPolicy.tags(for: eligible, message: unsafe).isEmpty)
  }

  func testRejectsAllUnverifiedOrRiskyMailIncludingHighPriority() {
    let message = mail("Weekly newsletter", "Our weekly newsletter is ready.")
    let eligible = result("Newsletters", importance: .high)
    for risk in [MailRisk.spam, .suspicious, .scam, .unknown] {
      var assessment = eligible
      assessment.risk = risk
      XCTAssertEqual(SmartTagPolicy.tags(for: assessment, message: message), [])
    }
    for complete: Bool? in [nil, false] {
      var assessment = eligible
      assessment.processingComplete = complete
      XCTAssertEqual(SmartTagPolicy.tags(for: assessment, message: message), [])
    }
    for reason in [
      "The model could not make a confident assessment.",
      "Security evidence conflicts with the ordinary-mail assessment.",
      "New reason from another version.",
    ] {
      var assessment = eligible
      assessment.reviewReasons = [FilingEvidence.routineFilingReview, reason]
      XCTAssertEqual(SmartTagPolicy.tags(for: assessment, message: message), [])
    }
    XCTAssertEqual(
      SmartTagPolicy.tags(for: eligible, message: mail("Newsletter", "", incomplete: true)), [])
    XCTAssertEqual(
      SmartTagPolicy.tags(for: eligible, message: mail("Newsletter", "", signals: ["dmarc:fail"])),
      [])
    var pending = eligible
    pending.source = .review
    XCTAssertEqual(SmartTagPolicy.tags(for: pending, message: message), [])
    pending = eligible
    pending.retryWhenAvailable = true
    XCTAssertEqual(SmartTagPolicy.tags(for: pending, message: message), [])
    XCTAssertEqual(
      SmartTagPolicy.tags(for: result("Review", importance: .high), message: message), [])
  }

  func testNewAndStoredHybridFilingHoldsRetainTagsWithoutACloudKey() async throws {
    actor NewsletterModel: LocalInference {
      var calls = 0
      func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
        calls += 1
        return
          #"{"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Newsletters","explanation":"A monthly bulletin.","uncertain":false}"#
      }
    }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let local = NewsletterModel()
    let engine = try IntelligenceEngine(
      directory: scratch, embedded: EmbeddedModel(directory: scratch),
      local: local, cloud: OpenAIAnalysis())
    let message = mail(
      "Monthly studio newsletter",
      "Our monthly newsletter includes reports from the studio and a calendar of public events.")
    let evaluated = await engine.triage(message, settings: AISettings(mode: .hybrid), apiKey: nil)
    XCTAssertEqual(evaluated.reviewReasons, [FilingEvidence.routineFilingReview])
    XCTAssertEqual(SmartTagPolicy.tags(for: evaluated, message: message), ["newsletter"])
    let calls = await local.calls
    XCTAssertEqual(calls, 1)
    var older = evaluated
    older.reviewReasons.append(IntelligenceError.authentication.localizedDescription)
    XCTAssertEqual(SmartTagPolicy.tags(for: older, message: message), ["newsletter"])
    var disputed = older
    disputed.reviewReasons.append("Financial or credential-related language requires verification.")
    XCTAssertEqual(SmartTagPolicy.tags(for: disputed, message: message), [])
  }
}
