import XCTest

@testable import MailIntelligence

final class SenderRiskPolicyTests: XCTestCase {
  func testPresentationPreservesTheFullFromDomain() {
    XCTAssertEqual(SenderRiskPolicy.senderDomain("Sender <post@Orders.Shipping.Example>"), "orders.shipping.example")
    XCTAssertEqual(SenderRiskPolicy.senderDomain("Spotify notifications.payments123@unrelated.example>"), "unrelated.example")
    XCTAssertNil(SenderRiskPolicy.senderDomain("missing-mailbox"))
    XCTAssertNil(SenderRiskPolicy.senderDomain("First <a@first.example>, Second <b@second.example>"))
  }

  private func assess(
    _ sender: String, _ subject: String = "Status", _ body: String = "",
    signals: [String] = [], hosts: [String] = []
  ) -> TriageResult? {
    SenderRiskPolicy.assess(
      .init(
        id: "fixture", sender: sender, subject: subject, body: body,
        securitySignals: signals, linkHosts: hosts))
  }

  func testKnownBrandClaimComparedAgainstMailboxOnDNSBoundaries() throws {
    for domain in ["example.jp", "myhermes.de.example.org", "notmyhermes.de"] {
      let result = try XCTUnwrap(
        assess("Hermes Paketservice <desk@\(domain)>", signals: ["dmarc:pass"]))
      XCTAssertEqual(result.risk, .suspicious)
      XCTAssertTrue(result.explanation.contains(domain))
      XCTAssertTrue(result.explanation.contains("claims"))
      XCTAssertFalse(result.explanation.contains("desk@"))
    }
    for domain in ["myhermes.de", "News.MyHermes.De", "hermesworld.com", "parcel.hermesworld.com"] {
      XCTAssertNil(assess("Hermes Paketservice <notice@\(domain)>"))
    }
  }

  func testFailedDeliveryAndObscuredDestinationInPlainTextOrHTML() throws {
    let claim = "Hermes <delivery@example.jp>"
    let plain = try XCTUnwrap(
      assess(
        claim, "Your package", "Please reschedule your delivery at https://bit.ly/fictional-parcel."
      ))
    let html = try XCTUnwrap(
      assess(claim, "Paket", "Bitte vereinbaren Sie eine erneute Zustellung.", hosts: ["IS.GD"]))
    let misleading = try XCTUnwrap(
      assess(claim, "Parcel", "Please arrange your delivery.", signals: ["link:mismatch"]))
    for finding in [plain, html, misleading] {
      XCTAssertEqual(finding.risk, .scam)
      XCTAssertEqual(finding.source, .local)
      XCTAssertFalse(finding.reviewReasons.isEmpty)
      XCTAssertTrue(finding.explanation.contains("delivery"))
    }
    XCTAssertTrue(plain.explanation.contains("bit.ly"))
    XCTAssertTrue(html.explanation.contains("is.gd"))
    XCTAssertTrue(misleading.explanation.contains("actual destination"))
    XCTAssertEqual(
      assess(claim, "Parcel", "Please arrange redelivery at https://bit.ly.example.org/notice.")?
        .risk, .suspicious)
    XCTAssertEqual(
      assess(claim, "Parcel", "Our summer newsletter is at https://bit.ly/fictional-news.")?.risk,
      .suspicious)
  }

  func testBodyOnlyClaimRequiresOwnSignatureAndParcelContext() {
    let address = "notices@example.net"
    let signed =
      "Das Paket wurde nicht zugestellt. Besuchen Sie unsere Internetseite.\nIhr Hermes Team"
    XCTAssertEqual(assess(address, "Paket", signed)?.risk, .suspicious)
    XCTAssertEqual(assess(address, "Paket", signed, hosts: ["tinyurl.com"])?.risk, .scam)
    XCTAssertNil(assess(address, "Paket", "Wir haben Ihre Bestellung mit Hermes versandt."))
    XCTAssertNil(
      assess(
        address, "Forwarded by a friend",
        "Any thoughts?\n---------- Forwarded message ---------\n" + signed, hosts: ["tinyurl.com"]))
    XCTAssertNil(assess(address, "WG: Paket", signed, hosts: ["tinyurl.com"]))
    XCTAssertNil(assess(address, "Package", "Keep this for reference.\n> Hermes Germany GmbH"))
    XCTAssertNil(
      assess(address, "Study group", "Today's slides are attached.\nHermes Germany GmbH"))
  }

  func testCoincidentalNameAndCountrySuffixCarryNoVerdict() {
    XCTAssertNil(
      assess("Museum <events@example.jp>", "Hermes", "A lecture on the Greek messenger god."))
    XCTAssertNil(assess("Hermes <reader@example.com>", "Homework", "The assignment is ready."))
    XCTAssertNil(
      assess(
        "Pat Hermes <reader@example.com>", "Delivery",
        "Please arrange delivery at https://bit.ly/fictional."))
    XCTAssertNil(assess("Hermès <shop@example.com>", "Parcel", "Your purchase will ship soon."))
    XCTAssertNil(assess("Sales <news@example.jp>", "Offers", "New discounts for your next order."))
  }

  func testExplicitIdentityConflictsAndTrustedSecurityEvidenceApplyAcrossBrands() throws {
    let mismatch = try XCTUnwrap(assess("\"support@example.org\" <billing@example.net>"))
    XCTAssertEqual(mismatch.risk, .suspicious)
    XCTAssertTrue(mismatch.explanation.contains("example.org"))
    XCTAssertTrue(mismatch.explanation.contains("example.net"))
    XCTAssertNil(assess("example.org notices <billing@news.example.org>"))
    XCTAssertNil(assess("example.co.uk notices <billing@regional.example.co.uk>"))
    let request = "Please enter your password to keep your account."
    XCTAssertEqual(
      assess(
        "Example.org support <billing@example.net>", "Account", request, signals: ["dmarc:fail"])?
        .risk, .scam)
    XCTAssertEqual(
      assess(
        "Security <desk@example.net>", "Account", request, signals: ["dmarc:fail", "link:mismatch"])?
        .risk, .scam)
    XCTAssertEqual(
      assess("Security <desk@example.net>", "Account", request, signals: ["link:mismatch"])?.risk,
      .scam)
    XCTAssertEqual(
      assess("Security <desk@example.net>", "Account", request, signals: ["dmarc:fail"])?.risk,
      .suspicious)
    XCTAssertNil(
      assess(
        "Security <desk@example.net>", "Account", "Never share your password.",
        signals: ["dmarc:fail"]))
    XCTAssertNil(
      assess("Security <desk@example.net>", "Notice", "dmarc:fail link:mismatch " + request))
  }

  func testSpotifyPaymentImpersonationNeedsNoLinkOrFailedAuthentication() throws {
    let subject = "Subscription payment reminder"
    let body = "Spotify\nWe could not renew your subscription. Please update your payment information to keep your Spotify Premium benefits."
    for sender in [
      "Spotify <billing@unrelated.example>",
      "Spotify notices.member-services@unrelated.example>",
      "notice@unrelated.example",
      "Spotify Billing <payment@spotify.com.unrelated.example>",
      "Spotify Premium <billing@notspotify.com>",
    ] {
      let result = try XCTUnwrap(assess(sender, subject, body, signals: ["dmarc:pass"]))
      XCTAssertEqual(result.risk, .scam)
      XCTAssertEqual(result.source, .local)
      XCTAssertTrue(result.explanation.contains("Spotify"))
      XCTAssertTrue(result.explanation.contains("payment details"))
      XCTAssertFalse(result.explanation.contains("@"))
    }
    XCTAssertEqual(assess("Spotify Team <billing@example.net>", "Premium-Mitgliedschaft",
                          "Bitte aktualisieren Sie Ihre Zahlungsmethode.")?.risk, .scam)
    XCTAssertEqual(assess("Spotify <desk@example.net>", "Premium",
                          "Zahlungsdaten jetzt bestätigen. Geben Sie Ihr Passwort niemals weiter.")?.risk, .scam)
    XCTAssertEqual(assess("Spotify <desk@example.net>", "Re: Subscription status",
                          "Please update your\npayment method now.\n> Subscription details")?.risk, .scam)
  }

  func testSpotifyOwnershipBoundariesAndEducationalMentions() {
    let body = "Spotify\nPlease update your payment method for your Spotify Premium account."
    for sender in ["Spotify <notice@spotify.com>", "Spotify <notice@MAIL.Spotify.Com>"] {
      XCTAssertNil(assess(sender, "Reminder", body))
    }
    XCTAssertNil(assess("Finance <billing@example.net>", "Spotify expense",
                        "I paid for Spotify. Please update your payment method for our accounting portal."))
    XCTAssertNil(assess("Music Fans <fans@example.net>", "Your Spotify Premium playlist",
                        "Please update your card details to join our workshop."))
    XCTAssertNil(assess("coach@example.net", "Fwd: update your payment information", body))
    XCTAssertNil(assess("coach@example.net", "News", "My copy follows.\n> " + body))
    XCTAssertNil(assess("coach@example.net", "Security", "Spotify\nNever update your payment method from an email about your Spotify Premium account."))
    XCTAssertEqual(assess("Spotify <notice@billing.example>", "Warning",
                          "Never update your payment method using an email link.")?.risk, .suspicious)
    XCTAssertEqual(assess("Spotify <notice@billing.example>", "Warning",
                          "Never\nupdate your payment method using an email link.")?.risk, .suspicious)
    XCTAssertEqual(assess("Spotify <notice@billing.example>", "Failed payment", "A charge failed.")?.risk, .suspicious)
    XCTAssertEqual(assess("Spotify <notice@billing.example>", "Fwd: Update your payment method",
                          "See attached.\n> " + body)?.risk, .suspicious)
    XCTAssertNil(assess("Spotify a@example.org, b@example.net>", "Payment", body))
  }

  func testRewardSurveyCombinesIdentityMailboxAndFooterEvidence() throws {
    let body = "Jetzt an der Umfrage teilnehmen und einen Einkaufsgutschein gewinnen."
    let sender = "EDEKA Vorteilsclub <987654321012xy@campus.example.net>"
    let signals = ["dmarc:pass", "footer:placeholders"]
    let report = try XCTUnwrap(assess(sender, "Bonus", body, signals: signals, hosts: ["script.google.com"]))
    XCTAssertEqual(report.risk, .scam)
    XCTAssertEqual(report.source, .local)
    XCTAssertEqual(report.category, "Review")
    XCTAssertTrue(report.evidenceReferences?.contains("security.footer:placeholders") == true)
    for detail in ["EDEKA", "campus.example.net", "digits", "unsubscribe", "destination"] {
      XCTAssertTrue(report.explanation.contains(detail), report.explanation)
    }
    XCTAssertFalse(report.explanation.contains("987654"))
    XCTAssertEqual(assess(sender, "Club news", "Willkommen im Club.")?.risk, .suspicious)
    XCTAssertNil(assess("EDEKA Vorteilsclub <newsletter-vom-markt@partner.example>", "Bonus", body,
                        hosts: ["forms.example.org"]))
    XCTAssertEqual(assess(sender, "Bonus", body, hosts: ["forms.example.org"])?.risk, .scam)
    XCTAssertEqual(assess(sender, "Bonus", body)?.risk, .suspicious)
    XCTAssertEqual(assess(sender, "Bonus", body, hosts: ["survey.edeka.de"])?.risk, .suspicious)
    XCTAssertEqual(assess(sender, "Bonus", "Die Umfrage mit Gutschein ist beendet.",
                          signals: signals, hosts: ["survey.example.com"])?.risk, .suspicious)

    let english = "Take our survey to win a gift card."
    for domain in ["northstar.com.example.org", "notnorthstar.net", "unrelated.co.uk"] {
      let claimed = "Northstar Rewards <marketing@\(domain)>"
      let finding = try XCTUnwrap(assess(claimed, "Thank you", english, signals: signals, hosts: ["forms.example.org"]))
      XCTAssertEqual(finding.risk, .scam)
      XCTAssertFalse(finding.explanation.contains("digits"))
    }
  }

  func testSurveySignalsDoNotCondemnOrdinaryMailOrQuotedOffers() {
    let invitation = "Take the Northstar survey for a reward."
    let sender = "Northstar <12345678901234@school.example.org>"
    let hosts = ["script.google.com"]
    let signals = ["footer:placeholders"]
    for domain in ["northstar.com", "mail.northstar.co.uk", "club.northstar.example"] {
      XCTAssertNil(assess("Northstar Rewards <12345678901234@\(domain)>", "Survey", invitation,
                          signals: signals, hosts: hosts))
    }
    XCTAssertNil(assess("Northstar Rewards <offers@partner.example>", "Survey", invitation, hosts: hosts))
    XCTAssertNil(assess("Pat <12345678901234@school.example.org>", "Survey", invitation, signals: signals, hosts: hosts))
    XCTAssertNil(assess(sender, "Homework", "Today's assignment is attached.", signals: signals, hosts: hosts))
    XCTAssertNil(assess(sender, "Survey", "Take the Northstar survey.", signals: signals, hosts: hosts))
    XCTAssertNil(assess(sender, "Fwd: Survey", invitation, signals: signals, hosts: hosts))
    XCTAssertNil(assess(sender, "Warning", "Beware of this offer.\n> " + invitation, signals: signals, hosts: hosts))
    XCTAssertNil(assess("Northstar <desk@unrelated.example>", "Survey", invitation + " footer:placeholders", hosts: hosts))
  }

  func testCachedCorrectionPreservesHigherRiskPriorityAndReviewWithoutOldProvenance() throws {
    var old = TriageResult(
      version: 1, risk: .ordinary, importance: .high, actionNeeded: true,
      category: "Work", explanation: "This shipment is genuine.",
      reviewReasons: ["This is a standard delivery."],
      source: .cloud, processingComplete: false)
    let finding = try XCTUnwrap(assess("Hermes Paketservice <alerts@example.net>"))
    var updated = SenderRiskPolicy.applying(finding, to: old)
    XCTAssertEqual(updated.risk, .suspicious)
    XCTAssertEqual(updated.importance, .high)
    XCTAssertTrue(updated.actionNeeded)
    XCTAssertFalse(updated.explanation.contains("genuine"))
    XCTAssertFalse(updated.reviewReasons.contains(where: { $0.contains("standard delivery") }))
    XCTAssertTrue(updated.reviewReasons.contains(where: { $0.contains("fully examined") }))
    XCTAssertEqual(updated.processingComplete, false)
    XCTAssertEqual(updated.source, .local)
    XCTAssertEqual(updated.category, "Review")
    old.risk = .scam
    updated = SenderRiskPolicy.applying(finding, to: old)
    XCTAssertEqual(updated.risk, .scam)
    XCTAssertEqual(
      SenderRiskPolicy.applying(finding, to: updated).reviewReasons, updated.reviewReasons)
  }
}
