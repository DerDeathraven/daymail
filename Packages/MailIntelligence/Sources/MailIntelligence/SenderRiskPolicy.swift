import Foundation

/// Local positive findings. A missing finding says nothing about whether a sender is genuine.
public enum SenderRiskPolicy {
  // Published by Hermes Germany at https://business.myhermes.de/sicherheit/.
  private static let hermesDomains = ["myhermes.de", "hermesworld.com"]
  private static let shorteners = [
    "is.gd", "bit.ly", "tinyurl.com", "t.co", "cutt.ly", "t.ly", "rb.gy",
  ]
  private static let incompleteReason = "Some text or attachments could not be fully examined."

  private static let hostPattern = #"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}"#
  private static let mailbox = regex(#"^[^\s<>@]+@("# + hostPattern + #")$"#)
  // Some Mail envelopes preserve "Display local@domain>" from a malformed From header.
  // Accept one plain display name and one mailbox. Never guess which address in a list is the sender.
  private static let missingOpeningBracket = regex(
    #"^([\p{L}][\p{L} -]{0,79}?) +([a-z0-9._%+!-]+@"# + hostPattern + #")>$"#)
  private static let displayedDomain = regex(#"(?<![\w.-])("# + hostPattern + #")(?![\w.-])"#)
  private static let rewardDisplay = regex(
    #"^([a-z][a-z0-9]{2,39})(?:[ -]+((?:vorteils|kunden|bonus)[ -]?club|rewards?(?: club)?|loyalty(?: club)?|club)|[ -]+(?:team|kundenservice|service))?$"#)
  private static let survey = regex(
    #"\b(?:umfrage\w*|(?:kunden)?befragung|fragebogen|survey|questionnaire)\b"#)
  private static let reward = regex(
    #"\b(?:dankeschön|geschenk\w*|(?:einkaufs)?gutschein\w*|belohnung\w*|gewinnen|prämie|gift\w*|voucher|reward\w*|prize|giveaway|win)\b"#)
  private static let participate = regex(
    #"\b(?:teilnehmen|nehmen sie\b.{0,60}\bteil|mitmachen|ausfüllen|(?:take|complete|start|answer|join|participate in)\b.{0,40}\b(?:survey|questionnaire))\b"#)
  private static let hermesDisplay = regex(
    #"^hermes(?:[\s-]+(?:germany(?: gmbh)?|gruppe|paket(?:versand|service|dienst)?|versand(?:service)?|zustell(?:ung|service)|kundenservice|parcel(?: service)?|delivery|logistik|logistics|team))(?:$|[\s-])"#
  )
  private static let parcel = regex(
    #"\b(parcel|package|shipment|deliver(?:y|ed)|redelivery|paket\w*|sendung\w*|zustell\w*|zugestellt|lieferung\w*)\b"#
  )
  private static let hermesSignature = regex(
    #"(?m)^\s*(?:(?:ihr(?:e[ns]?)?|your)\s+)?hermes[ -](?:germany(?: gmbh)?|(?:kundenservice|paketservice|team|delivery team))\s*[.!]?\s*$"#
  )
  // https://support.spotify.com/us/article/spotify-email-legit/
  private static let spotifyDisplay = regex(
    #"^spotify(?:[ -]+(?:premium|billing|payments?|support|team|kundenservice|abrechnung|ab))*$"#)
  private static let spotifyLetterhead = regex(
    #"\A\s*spotify(?:[ \t]+(?:premium|support|billing))?[ \t]*[.!]?[ \t]*(?:\r?\n|$)"#)
  private static let spotifyAccount = regex(
    #"\b(?:your|dein(?:e[rmns]?)?|ihr(?:e[rmns]?)?)\s+spotify[ -]+(?:premium\b|account\b|subscription\b|konto\b|abo\b)"#)
  private static let paymentUpdate = regex(
    #"\b(?:update|confirm|verify|provide|enter|submit|replace)\s+(?:(?:your|the|a|new)\s+){0,2}(?:(?:payment|billing)\s+(?:method|details|info(?:rmation)?)|(?:credit |debit )?card (?:details|number))\b"#
      + #"|\b(?:aktualisier(?:e|en)|bestätig(?:e|en)|hinterleg(?:e|en)|änder(?:e|n))\s+(?:(?:bitte|sie|jetzt|ihre[nm]?|deine[nm]?)\s+){0,4}(?:zahlungs(?:methode|daten|informationen|mittel)|kartendaten)\b"#
      + #"|\b(?:zahlungs(?:methode|daten|informationen|mittel)|kartendaten)\s+(?:jetzt\s+)?(?:aktualisieren|bestätigen|hinterlegen|eingeben|ändern)\b"#)
  private static let paymentWarning = regex(
    #"\b(?:never|do not|don['’]t|won['’]t ask|will not ask|how to|niemals|keinesfalls|nicht|nie)\b"#)
  private static let webURL = regex(#"https?://[^\s<>"']{1,2048}"#)
  private static let deliveryRequest = regex(
    #"\b(?:redelivery|re[- ]?schedule.{0,30}delivery|(?:arrange|book|confirm|schedule).{0,30}delivery|(?:confirm|update|verify).{0,30}(?:delivery|shipping) address|erneut\w* zustellung|zustell\w*.{0,30}(?:vereinbaren|buchen|bestätigen)|lieferadresse.{0,30}(?:ändern|bestätigen|aktualisieren))\b"#
  )
  private static let failedDelivery = regex(
    #"\b(?:delivery (?:failed|attempt)|(?:could not|couldn't|unable to) (?:be )?deliver\w*|nicht zugestellt|zustell\w*.{0,20}(?:nicht möglich|fehlgeschlagen))\b"#
  )
  private static let visitRequest = regex(
    #"\b(?:visit|click|follow|use the link|open the|besuchen|klicken|rufen sie|öffnen sie|nutzen sie)\b"#
  )
  private static let sensitiveRequest = regex(
    #"\b(?:(?:enter|send|give|provide|share|submit|verify|confirm)\b.{0,40}\b(?:password|credentials|one[- ]time code|card (?:number|details))|(?:pay|transfer)\b.{0,40}\b(?:fee|charge|funds|money)|(?:passwort|zugangsdaten|kartendaten|kreditkartennummer)\b.{0,40}\b(?:eingeben|senden|bestätigen)|(?:geben|senden|bestätigen) sie\b.{0,40}\b(?:passwort|zugangsdaten|kartendaten)|(?:gebühr\w*.{0,30}bezahlen|bezahlen sie.{0,30}gebühr\w*))\b"#
  )
  private static let warning = regex(
    #"\b(?:never|do not|don't|will not|won't|niemals|nie|nicht)\b.{0,40}\b(?:enter|send|give|provide|share|submit|verify|pay|passwort|zugangsdaten|eingeben|senden)\b"#
  )

  private static func regex(_ pattern: String) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
  }

  private static func match(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult?
  {
    regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
  }

  private static func within(_ host: String, _ domain: String) -> Bool {
    host == domain || host.hasSuffix("." + domain)
  }

  private static func requestsPaymentUpdate(in text: String) -> Bool {
    // Wrapped text remains one sentence. An unrelated security warning in a separate sentence
    // does not cancel an explicit request to change payment details.
    text.components(separatedBy: CharacterSet(charactersIn: ".!?;")).contains {
      match(paymentUpdate, in: $0) != nil && match(paymentWarning, in: $0) == nil
    }
  }

  private struct Sender {
    let display, domain: String
    let mailboxName: Substring

    var mostlyDigits: Bool {
      guard mailboxName.utf8.count >= 10 else { return false }
      let digits = mailboxName.count { $0.isASCII && $0.isNumber }
      return digits >= 10 && digits * 3 >= mailboxName.count * 2
    }
  }

  private static func senderParts(_ sender: String) -> Sender? {
    let source = sender.trimmingCharacters(in: .whitespacesAndNewlines)
    guard source.utf8.count <= 1024 else { return nil }
    var display = ""
    var address = source
    if let start = source.lastIndex(of: "<"), source.last == ">" {
      display = source[..<start].trimmingCharacters(
        in: CharacterSet.whitespaces.union(
          CharacterSet(charactersIn: "\"")))
      address = String(source[source.index(after: start)..<source.index(before: source.endIndex)])
    } else if let found = match(missingOpeningBracket, in: source),
              let name = Range(found.range(at: 1), in: source),
              let bare = Range(found.range(at: 2), in: source) {
      display = String(source[name])
      address = String(source[bare])
    }
    guard let found = match(mailbox, in: address),
      let range = Range(found.range(at: 1), in: address)
    else { return nil }
    return Sender(display: display, domain: address[range].lowercased(), mailboxName: address.prefix { $0 != "@" })
  }

  /// Full From domain for presentation, including subdomains used in impersonation checks.
  public static func senderDomain(_ raw: String) -> String? {
    // A list of From addresses cannot identify a single author for display.
    guard let parts = senderParts(raw), !parts.display.contains(">") else { return nil }
    return parts.domain
  }

  private static func displayedConflict(_ display: String, domain: String) -> String? {
    guard let found = match(displayedDomain, in: display),
      let range = Range(found.range(at: 1), in: display)
    else { return nil }
    let claim = display[range].lowercased()
    if within(domain, claim) || within(claim, domain) { return nil }
    if let first = PrivacyFilter.domain(claim), first == PrivacyFilter.domain(domain) { return nil }
    return claim
  }

  /// A marketing partner may use its own domain. Require independent evidence before
  /// warning, and a linked invitation before assigning the strongest band.
  private static func rewardImpersonation(
    sender: Sender, text: String, hosts: [String], numbered: Bool, placeholderFooter: Bool
  ) -> (reason: String, scam: Bool)? {
    guard let claim = match(rewardDisplay, in: sender.display),
      let range = Range(claim.range(at: 1), in: sender.display)
    else { return nil }
    let brand = String(sender.display[range])
    let key = brand.lowercased()
    let loyaltyClub = claim.range(at: 2).location != NSNotFound
    let rewardSurvey = match(survey, in: text) != nil && match(reward, in: text) != nil
    // For ordinary display names, require the same name in a reward survey.
    if !loyaltyClub {
      guard rewardSurvey,
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(Substring(key))
      else { return nil }
    }
    func aligned(_ host: String) -> Bool {
      // Ignore subdomains controlled by another registrant, including brand.de.example.org.
      let domain = PrivacyFilter.domain(host) ?? host.lowercased().split(separator: ".").suffix(2).joined(separator: ".")
      return domain.split(separator: ".").first == Substring(key)
    }
    guard !aligned(sender.domain) else { return nil }
    let outside = !hosts.isEmpty && !hosts.prefix(64).contains(where: aligned)
    var reason = "The sender claims to represent \(brand), but the From domain (\(sender.domain)) does not match that name."
    if rewardSurvey { reason += " The message offers a reward for taking a survey." }
    if numbered { reason += " The mailbox name is long and mostly digits." }
    if placeholderFooter { reason += " The unsubscribe and legal or privacy labels have no destination." }
    if outside { reason += " The web links also use unrelated domains." }
    return (reason, rewardSurvey && outside && match(participate, in: text) != nil)
  }

  private static func shortenedLink(in text: String, hosts: [String]) -> String? {
    func shortened(_ hostname: String) -> String? {
      let host = hostname.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
      return shorteners.first { within(host, $0) }
    }
    for hostname in hosts.prefix(64) {
      if let value = shortened(hostname) { return value }
    }
    for found in webURL.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(64) {
      if let range = Range(found.range, in: text),
        let host = URLComponents(string: String(text[range]))?.host,
        let value = shortened(host)
      {
        return value
      }
    }
    return nil
  }

  /// Uses the actual From mailbox, authored content and locally extracted link/authentication evidence.
  /// A DMARC result here must already have been validated by the receiving transport.
  public static func assess(_ message: MessageEvidence) -> TriageResult? {
    guard let sender = senderParts(message.sender) else { return nil }
    let authenticationFailed = message.securitySignals.contains("dmarc:fail")
    let linkMismatch = message.securitySignals.contains("link:mismatch")
    let displayed = displayedConflict(sender.display, domain: sender.domain)
    let subject = String(message.subject.prefix(1024))
    let body = String(message.body.prefix(24_000))
    let placeholderFooter = message.securitySignals.contains("footer:placeholders")
    let numbered = sender.mostlyDigits
    let checkOffer = !sender.display.isEmpty && (placeholderFooter || numbered)
    guard
      authenticationFailed || linkMismatch || displayed != nil || checkOffer
        || sender.display.localizedCaseInsensitiveContains("hermes")
        || body.localizedCaseInsensitiveContains("hermes")
        || sender.display.localizedCaseInsensitiveContains("spotify")
        || body.localizedCaseInsensitiveContains("spotify")
    else { return nil }
    // The full decoded body can contain another author's signature and link destinations.
    let authoredPrefix = AuthoredMailText.beforeQuotation(in: body)
    let authored = String(authoredPrefix)
    let replying = AuthoredMailText.isReplyOrForward(subject)
    let ownText = subject + "\n" + authored
    let includeHTML = authoredPrefix.endIndex == body.endIndex && !replying
    let offer = checkOffer && includeHTML
      ? rewardImpersonation(sender: sender, text: ownText, hosts: message.linkHosts,
                            numbered: numbered, placeholderFooter: placeholderFooter)
      : nil
    var explanation = offer?.reason
    var spotifyPaymentRequest = false
    if !within(sender.domain, "spotify.com") {
      let claimedInDisplay = match(spotifyDisplay, in: sender.display) != nil
      let claimedInBody = !replying && match(spotifyLetterhead, in: authored) != nil
        && match(spotifyAccount, in: authored) != nil
      if claimedInDisplay || claimedInBody {
        spotifyPaymentRequest = requestsPaymentUpdate(in: authored) || (!replying && requestsPaymentUpdate(in: subject))
        if claimedInDisplay || spotifyPaymentRequest {
          explanation =
            "The message claims to be from Spotify. Its From domain (\(sender.domain)) is outside spotify.com."
        }
      }
    }
    if !hermesDomains.contains(where: { within(sender.domain, $0) }) {
      let brandedDisplay = match(hermesDisplay, in: sender.display) != nil
      let contextualClaim =
        sender.display.lowercased() == "hermes"
        || (!replying && match(hermesSignature, in: authored) != nil)
      if brandedDisplay || (contextualClaim && match(parcel, in: ownText) != nil) {
        explanation =
          "The message claims to be from Hermes. Its From domain (\(sender.domain)) differs from the known Hermes Germany domains myhermes.de and hermesworld.com."
      }
    }
    if explanation == nil, let displayed {
      explanation =
        "The sender’s display name claims \(displayed), but the actual From address uses \(sender.domain)."
    }
    let misleading = includeHTML && linkMismatch
    guard explanation != nil || authenticationFailed || misleading else { return nil }
    let shortened = shortenedLink(in: authored, hosts: includeHTML ? message.linkHosts : [])
    let sensitive =
      match(sensitiveRequest, in: ownText) != nil && match(warning, in: ownText) == nil
    let redelivery =
      match(deliveryRequest, in: ownText) != nil
      || (match(failedDelivery, in: ownText) != nil && match(visitRequest, in: ownText) != nil)
    let riskyLink = misleading || shortened != nil
    let identityConflict = explanation != nil
    guard
      identityConflict || (authenticationFailed && (sensitive || riskyLink))
        || (misleading && sensitive)
    else { return nil }

    var reasons = [String]()
    if let explanation { reasons.append(explanation) }
    if authenticationFailed {
      reasons.append("The receiving service reported a DMARC failure for the From domain.")
    }
    if misleading { reasons.append("A link shows a different host from its actual destination.") }
    if let shortened {
      reasons.append("A link uses \(shortened), which hides its final destination.")
    }
    if spotifyPaymentRequest {
      reasons.append("It asks the recipient to update or provide payment details.")
    } else if sensitive {
      reasons.append("The message requests sensitive information or a payment.")
    } else if redelivery {
      reasons.append("It asks the recipient to take action on a delivery.")
    }
    let corroborated =
      offer?.scam == true || spotifyPaymentRequest
      || ((sensitive || redelivery) && (riskyLink || (identityConflict && authenticationFailed)))
    let incomplete =
      message.incomplete || !message.attachments.isEmpty || message.body.utf8.count > 24_000
    var review = ["Check the request through an independently known contact or website."]
    if incomplete { review.append(incompleteReason) }
    return TriageResult(
      version: 1, risk: corroborated ? .scam : .suspicious, importance: .unknown,
      actionNeeded: false, category: "Review", explanation: reasons.joined(separator: " "),
      reviewReasons: review, source: .local,
      evidenceReferences: ["message.sender", "message.subject", "message.body"]
        + (offer != nil && placeholderFooter ? ["security.footer:placeholders"] : [])
        + (offer != nil && !message.linkHosts.isEmpty ? ["message.linkHosts"] : [])
        + message.securitySignals.filter { ["dmarc:fail", "link:mismatch"].contains($0) }.map {
          "security." + $0
        },
      processingComplete: !incomplete)
  }

  /// Carry forward structured fields only. An old free-text review can repeat a false sender claim.
  public static func applying(_ finding: TriageResult, to prior: TriageResult?) -> TriageResult {
    guard let prior else { return finding }
    var result = finding
    if prior.risk == .scam { result.risk = .scam }
    result.importance = prior.importance
    result.actionNeeded = prior.actionNeeded
    if prior.processingComplete == false || prior.reviewReasons.contains(incompleteReason) {
      result.processingComplete = false
      if !result.reviewReasons.contains(incompleteReason) {
        result.reviewReasons.append(incompleteReason)
      }
    }
    return result
  }
}
