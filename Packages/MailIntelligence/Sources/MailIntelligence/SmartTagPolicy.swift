import Foundation

/// Local labels for an already assessed message. Tags do not authorize a mailbox action.
public enum SmartTagPolicy {
  private static func regex(_ pattern: String) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines])
  }
  private static func matches(_ pattern: NSRegularExpression, in text: String) -> Bool {
    pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
  }

  private static let footer = regex(
    #"^[ \t]*(?:--[ \t]*$|unsubscribe\b|manage (?:your )?(?:email |newsletter )?(?:preferences|subscriptions)\b|(?:sign up|subscribe) (?:to|for) (?:our|the) newsletter\b|you(?:'re| are) receiving this email because\b|newsletter (?:abonnieren|abmelden|abbestellen)\b|vom newsletter abmelden\b|sie erhalten diese e-mail, weil\b)"#
  )
  private static func phrases(_ alternatives: String...) -> NSRegularExpression {
    regex(#"\b(?:"# + alternatives.joined(separator: "|") + #")\b"#)
  }

  private static let administrative = phrases(
    #"confirm (?:your|the) (?:email|subscription)|unsubscribe|subscription confirmation"#,
    #"newsletter[- ](?:anmeldung|abmeldung)|anmeldung bestätigen|newsletter abbestellen"#,
    #"(?:draft|edit|proofread|approve) (?:the |our )?newsletter|newsletter (?:draft|entwurf)"#)
  private static let transactionalTitle = phrases(
    #"invoice|receipt|payment (?:confirmation|received|failed)|password reset|verification code|security alert"#,
    #"rechnung|quittung|zahlungsbestätigung|zahlungseingang|passwort zurücksetzen|bestätigungscode|sicherheitswarnung"#)
  private static let accountNotice = phrases(
    #"(?:confirm|verify) (?:your|the) (?:email address|subscription)|your (?:verification|one-time) code is"#,
    #"we(?: have|['’]ve)? received your payment|(?:your|the) (?:receipt|invoice) (?:is attached|for your (?:order|purchase))"#,
    #"(?:bitte )?bestätig(?:e|en sie) (?:deine|ihre) (?:anmeldung|e-mail-adresse)|abonnement bestätigen|(?:ihre|deine) zahlung ist eingegangen"#)
  private static let namedEdition = phrases(
    #"newsletter|digest|news roundup|briefing|rundbrief|wochenrückblick|monatsrückblick|presseschau"#
  )
  private static let recurringPublication = phrases(
    #"(?:daily|weekly|monthly|quarterly|this week['’]s)\s+(?:newsletter|mailing|digest|roundup|briefing|bulletin|edition|highlights)"#,
    #"(?:news|stories) (?:of the week|from this week)"#,
    #"(?:wöchentlich\w*|monatlich\w*)\s+(?:newsletter|rundbrief|rückblick|ausgabe)"#,
    #"(?:in|aus) dieser ausgabe|diese woche im überblick"#)
  private static let recap = phrases(
    #"(?:week|month|year)[ -]in[ -]review|(?:weekly|monthly|annual|yearly) (?:recap|highlights)"#,
    #"jahresrückblick|highlights (?:der woche|des monats|des jahres)"#)
  // An opt-out for this mailing is evidence of distribution; inviting someone to subscribe is not.
  private static let optOut = regex(
    #"(?:^|[|·])[ \t]*(?:unsubscribe(?:[ \t]+(?:here|from (?:this|the|our) (?:list|newsletter|emails?)))?|vom newsletter abmelden|newsletter (?:abbestellen|abmelden))(?=[ \t]*(?:$|[<(|·\[]|https?://))"#)
  private static let order = phrases(
    #"order (?:confirmation|receipt)|(?:thank you|thanks) for (?:your|the) (?:order|purchase)"#,
    #"(?:we have|we['’]ve|we) (?:received|confirmed) your order"#,
    #"your (?:order|purchase)(?:\s+[#\w-]{1,20}){0,3}\s+(?:confirmed|placed|received|shipped|dispatched|delivered|on (?:its|the) way)"#,
    #"your order (?:is|was|has been) (?:being )?processed"#,
    #"bestellbestätigung|kaufbestätigung|kaufbeleg|(?:danke|vielen dank) für (?:ihre|deine) bestellung"#,
    #"(?:ihre|deine) bestellung.{0,60}\b(?:aufgegeben|erhalten|bestätigt|bearbeitet|versandt|verschickt|versendet|unterwegs|zugestellt)"#,
    #"bestell(?:nummer|nr\.)\s*[:# -]*[A-Z-]*\d[\w-]*|order (?:number|no\.|#)\s*[:# -]*[A-Z-]*\d[\w-]*"#
  )
  private static let parcelStatus = phrases(
    #"(?:parcel|package|shipment|order)\b.{0,64}\b(?:out for delivery|shipped|dispatched|delivered|in transit|on (?:its|the) way|arriv(?:es|ing)|scheduled for delivery)"#,
    #"(?:shipping|shipment) confirmation|(?:track|tracking for) your (?:parcel|shipment|package)"#,
    #"your delivery (?:is on its way|arrives|is scheduled for (?:today|tomorrow))"#,
    #"(?:paket|sendung|bestellung|lieferung)\b.{0,64}\b(?:unterwegs|versandt|versendet|verschickt|zugestellt|in zustellung|wird.{0,18}geliefert|trifft.{0,18}ein|übergeben)"#,
    #"paketankündigung|zustellbenachrichtigung|versandbestätigung|versandbenachrichtigung|sendungsverfolgung"#)
  private static let software = phrases(
    #"software (?:package|delivery|release)|(?:deployment|release|build|project) (?:package|delivery|pipeline)"#,
    #"softwarepaket|paketmanager|release-pipeline|projektauslieferung"#)
  private static let forwarded = regex(#"^\s*(?:fw|fwd|wg)\s*:"#)

  private static let cloudAvailabilityReasons = Set(
    [
      IntelligenceError.authentication, .budget, .service, .unsupportedModel,
    ].map(\.localizedDescription))

  /// Profile metadata can identify an explicitly named publication before a model assessment.
  /// Callers must also have evidence of a mailing-list envelope.
  public static func namesPublication(subject: String, listDescription: String?) -> Bool {
    let title = String(subject.prefix(500))
    guard !AuthoredMailText.isReplyOrForward(title), !matches(administrative, in: title),
      !matches(transactionalTitle, in: title), !matches(order, in: title), !matches(parcelStatus, in: title)
    else { return false }
    return matches(namedEdition, in: title + "\n" + (listDescription ?? ""))
  }

  private static func permitsTags(_ result: TriageResult, message: MessageEvidence) -> Bool {
    guard result.isCompleteOrdinaryAssessment, !message.incomplete, !message.hasNegativeSecuritySignal
    else { return false }
    if result.reviewReasons.isEmpty { return true }
    // Older hybrid assessments can include an unavailable-cloud reason alongside a filing hold.
    return result.source == .local
      && result.reviewReasons.contains(FilingEvidence.routineFilingReview)
      && result.reviewReasons.allSatisfy {
        $0 == FilingEvidence.routineFilingReview || cloudAvailabilityReasons.contains($0)
      }
  }

  public static func tags(for result: TriageResult, message: MessageEvidence) -> [String] {
    guard permitsTags(result, message: message) else { return [] }
    let subject = String(message.subject.prefix(500))
    let important = result.importance == .high
    // A forward without quote markers has no reliable boundary for its author's own content.
    if matches(forwarded, in: subject) { return important ? ["important"] : [] }
    let title = AuthoredMailText.isReplyOrForward(subject) ? "" : subject
    let body = String(AuthoredMailText.beforeQuotation(in: String(message.body.prefix(12_500))))
    let end =
      footer.firstMatch(in: body, range: NSRange(body.startIndex..., in: body))
      .flatMap { Range($0.range, in: body)?.lowerBound } ?? body.endIndex
    let content = title + "\n" + body[..<end]
    let shopping = matches(order, in: content)
    let delivery = !matches(software, in: content) && matches(parcelStatus, in: content)
    let recurring = matches(recurringPublication, in: content)
    let named = matches(namedEdition, in: title)
    let newsletterCategory = result.category == "Newsletters"
    let distributionOrRecap = newsletterCategory && !AuthoredMailText.isReplyOrForward(subject)
      && !shopping && !delivery && !matches(transactionalTitle, in: title) && !matches(accountNotice, in: content)
      && (message.hasMailingListHeaders || matches(recap, in: content) || matches(optOut, in: body))
    let newsletter = !matches(administrative, in: title)
      && ((newsletterCategory && (named || recurring)) || (named && recurring) || distributionOrRecap)
    var tags = [String]()
    if newsletter { tags.append("newsletter") }
    if important { tags.append("important") }
    if !newsletter {
      if shopping { tags.append("shopping") }
      if delivery { tags.append("delivery") }
    }
    return tags
  }
}
