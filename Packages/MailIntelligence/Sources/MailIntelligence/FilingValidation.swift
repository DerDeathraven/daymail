import Foundation

/// Updated only when a named model revision, routing policy and a fresh held-out evaluation
/// support automatic movement for that category. Personal rule validation is an additional gate.
public enum FilingValidation {
  public static let approvedLocalCategories: Set<String> = []
}

enum FilingEvidence {
  static let routineFilingReview = "This routine classification needs review before filing."
  static let unresolvedPaymentReview =
    "The message reports an unsuccessful payment and asks the recipient to resolve it."
  private static let unsuccessfulPayment = try! NSRegularExpression(
    pattern: #"\b(?:(?:lastschrift|abbuchung|zahlung|beitrag)\s+(?:(?:wurde|ist)\s+)?(?:zurückgegeben|zurückgewiesen|fehlgeschlagen|nicht eingegangen)|(?:direct debit|payment)\s+(?:(?:has been|was|is)\s+)?(?:returned|declined|rejected|not received)|(?:returned|declined|rejected)\s+(?:your|the)\s+(?:direct debit|payment))\b"#)
  private static let paymentRequest = try! NSRegularExpression(
    pattern: #"\b(?:bitte\s+(?:klären|kläre|begleichen|überweisen|zahlen|kontaktieren|melden)|(?:please|you must|you need to)\s+(?:resolve|settle|pay|arrange payment|contact (?:us|your bank))|(?:unless you|if you (?:do not|don['’]t))\s+(?:contact us|pay|resolve|settle))\b"#)
  private static let hypotheticalPayment = try! NSRegularExpression(
    pattern: #"\b(?:if|falls|wenn)\b[^.,;:!?\n]{0,80}\z"#)

  static func hasUnresolvedPaymentRequest(subject: String, body: String) -> Bool {
    let subject = String(subject.prefix(500))
    let title = AuthoredMailText.isReplyOrForward(subject) ? "" : subject
    let authored = AuthoredMailText.beforeQuotation(in: String(body.prefix(12_500)))
    let text = (title + "\n" + authored).lowercased()
    let range = NSRange(text.startIndex..., in: text)
    guard paymentRequest.firstMatch(in: text, range: range) != nil else { return false }
    return unsuccessfulPayment.matches(in: text, range: range).contains { match in
      let beforeFailure = NSRange(location: 0, length: match.range.location)
      return hypotheticalPayment.firstMatch(in: text, range: beforeFailure) == nil
    }
  }

  /// A local model's label alone is insufficient to hide a message. Require a clear type of
  /// routine correspondence plus corroboration and exclude requests, deadlines and risk signals.
  static func uncertainty(
    for evidence: PreparedEvidence, assessment: TriageWire, requireLocalFilingProof: Bool,
    ownerProvidedDestination: Bool
  ) -> String? {
    let subject = evidence.subject.lowercased()
    let body = evidence.body.lowercased()
    let all = subject + "\n" + body
    let requests = contains(
      all,
      #"\b(please\s+(?:send|review|respond|reply|verify|confirm|approve|call|sign|return|collect|pay)|(?:need|requires?)\s+your|you\s+(?:must|need to|are required to)|action\s+(?:is\s+)?required|bitte\s+(?:antworten|prüfen|senden|holen|bestätigen|unterzeichnen|überweisen)|wir\s+(?:benötigen|brauchen)\s+ihre|sie\s+müssen)\b"#
    )
    let timeOrEmergency = contains(
      all,
      #"\b(emergency|urgent|immediately|asap|noon|deadline|overdue|last chance|suspended|cancell?ed|outage|evacuation|school closure|dringend|umgehend|sofort|notfall|frist|fristen|gekündigt|ausfall|gesperrt|abgesagt|verfällt|erkrankt|rohrbruch)\b"#
    )
    let financialOrSecurity = contains(
      all,
      #"\b(credentials?|passwords?|passwörter|passwort|kennwort|tan|pins?|security code|one.time code|wire transfer|bank details|credit card number|kontodaten|bankverbindung|zugangsdaten|gutscheincodes?|gift cards?|unpaid|rücklastschrift|mahnung|payment failed|zahlungsaufforderung)\b"#
    )
    if assessment.risk == .ordinary && financialOrSecurity {
      return "Financial or credential-related language requires verification."
    }
    if requests || timeOrEmergency {
      if !assessment.actionNeeded && assessment.importance != .high {
        return
          "The message contains a request or a time-sensitive warning that conflicts with the model's priority rating."
      }
    }
    guard requireLocalFilingProof, assessment.risk == .ordinary, !assessment.actionNeeded,
      assessment.importance != .high
    else { return nil }
    guard !requests && !timeOrEmergency && !financialOrSecurity else {
      return "Action or security signals require review before filing."
    }
    if ownerProvidedDestination {
      // A template-matching subject can still introduce a new personal request in the body.
      let question =
        #"\b(can|could|would) you\b|\b(kannst|könntest|würdest) du\b|\b(können|könnten|würden) sie\b"#
      if contains(all, question) {
        return "The message asks the recipient a question and needs review."
      }
      return nil
    }
    if assessment.category == "Receipts" && receiptCandidate(evidence) { return nil }
    return routineFilingReview
  }

  static func receiptCandidate(_ evidence: PreparedEvidence) -> Bool {
    guard !evidence.incomplete,
      evidence.signals.allSatisfy({ !$0.hasSuffix(":fail") && !$0.hasSuffix(":mismatch") })
    else { return false }
    let subject = evidence.subject.lowercased()
    let body = evidence.body.lowercased()
    let all = subject + "\n" + body
    // A reply, question, dispute, conditional payment or copied receipt needs context from the user.
    let exceptions =
      #"(?im)(?:^\s*(?:re|aw|fwd?|wg):|^\s*>|[?]|original message|weitergeleitete nachricht|\b(?:refund|dispute|unpaid|failed|outstanding|overdue|urgent|pending|declined|suspended|reversed|missing|incorrect|mistake|review|verify|approval|action required|password|credential|erneut|dringend|offen|ausstehend|rücklastschrift|erstattung|storniert|abgelehnt|mahnung|prüfen|fehlgeschlagen|widerspruch|korrektur|antworten|passwort|freigabe|tan|kennwort|entwurf)\b)"#
    guard !contains(all, exceptions) else { return false }
    let title =
      #"\b(receipts?|proof of payment|payment confirmation|quittung|kassenbon|beleg|kaufbeleg|kassenbeleg|zahlungsbeleg|zahlungsbestätigung|bezahlbeleg|zahlungsquittung|zahlungsnachweis)\b"#
    let settlement =
      #"\b(paid|payment.{0,30}(?:received|processed|successful|complete|settled)|received.{0,24}(?:payment|funds)|charged.{0,15}(?:card|account)|thank you for (?:your |the )?(?:purchase|payment)|bezahlt|beglichen|zahlungseingang|zahlung.{0,30}(?:erhalten|bestätigt|eingegangen|verbucht|erfolgreich)|vollständig verbucht|betrag.{0,24}(?:abgebucht|bezahlt|eingezogen))\b"#
    return contains(subject, title) && contains(body, settlement)
  }
  private static func contains(_ text: String, _ pattern: String) -> Bool {
    text.range(of: pattern, options: .regularExpression) != nil
  }
}
