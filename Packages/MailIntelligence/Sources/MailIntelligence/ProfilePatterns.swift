import CryptoKit
import Foundation
import NaturalLanguage

public enum MailPatternKind: String, Sendable, Identifiable {
  case mailbox, writing
  public var id: String { rawValue }
}

/// The only mail-derived values in a synthesis request are counts indexed by
/// these fixed categories. Never add keys derived from mail, including n-grams.
private enum Pattern: String, CaseIterable {
  case technicalSupport, accountAccess, fileUploads, sizeLimits, digitalDownloads, instructions
  case orders, shipping, refunds, invoices, payments, subscriptions, sales, appointments
  case projectCoordination, jobs, property, education, events, travel, newsletters, notifications
  case asksForHelp, asksForChange, asksForStatus, asksForApproval, question, deadline, blocked, urgent
  case greetingHi, greetingHello, greetingDear, greetingInformal, greetingFormal, noStandardGreeting
  case formalAddress, familiarAddress, contractions, gratitude, politeRequest, directRequest
  case firstPersonSingular, firstPersonPlural, apology, enthusiastic, conversational, emoji
  case brief, mediumLength, detailed, shortSentences, multipleParagraphs, lists
  case warmClosing, formalClosing, thanksClosing

  static let topics: [(Pattern, Set<String>)] = [
    (.technicalSupport, ["support","issue","problem","bug","error","broken","fehler","hilfe","funktioniert"]),
    (.accountAccess, ["account","password","login","signin","passwort","konto","zugang","anmeldung"]),
    (.fileUploads, ["upload","uploading","uploads","hochladen","hochgeladen","datei","file","pdf"]),
    (.sizeLimits, ["limit","limits","megabytes","megabyte","mb","gb","quota","storage","speicher","dateigröße"]),
    (.digitalDownloads, ["download","downloads","herunterladen","digital","license","lizenz"]),
    (.instructions, ["manual","instructions","anleitung","anleitungen","tutorial","handbuch"]),
    (.orders, ["order","orders","purchase","bestellung","bestellt","kauf"]),
    (.shipping, ["delivery","shipment","shipping","parcel","lieferung","versand","paket"]),
    (.refunds, ["refund","return","refunds","erstattung","rückerstattung","rückgabe"]),
    (.invoices, ["invoice","invoices","receipt","rechnung","rechnungen","beleg"]),
    (.payments, ["payment","paid","billing","zahlung","bezahlt","überweisung"]),
    (.subscriptions, ["subscription","renewal","unsubscribe","abo","kündigung","abonnement"]),
    (.sales, ["offer","proposal","quote","pricing","angebot","preis","anfrage"]),
    (.appointments, ["meeting","call","appointment","schedule","availability","termin","besprechung"]),
    (.projectCoordination, ["milestone","project","projectplan","sprint","projekt","entwurf","feedback"]),
    (.jobs, ["job","application","interview","recruiting","position","bewerbung","stelle"]),
    (.property, ["rent","lease","landlord","tenant","miete","wohnung","mieter"]),
    (.education, ["school","course","student","class","kurs","schule","unterricht"]),
    (.events, ["invite","invitation","event","conference","einladung","veranstaltung"]),
    (.travel, ["booking","flight","hotel","itinerary","buchung","reise","flug"]),
    (.newsletters, ["newsletter","digest","roundup","rundbrief"]),
    (.notifications, ["notification","alert","confirmation","benachrichtigung","bestätigung"]),
    (.asksForHelp, ["help","assist","hilfe","helfen","unterstützen"]),
    (.asksForChange, ["increase","raise","extend","change","update","erhöhen","ändern","erweitern"]),
    (.asksForStatus, ["status","progress","when","wann","stand","fortschritt"]),
    (.asksForApproval, ["approve","approval","confirm","freigabe","bestätigen","genehmigen"]),
    (.deadline, ["deadline","due","tomorrow","today","frist","fällig","morgen","heute"]),
    (.blocked, ["blocked","failed","unable","cannot","fails","blockiert","gesperrt","fehlgeschlagen"]),
    (.urgent, ["urgent","urgently","asap","dringend","sofort"])
  ]
}

private enum LanguageGroup: String, CaseIterable { case incoming, english, german, other }

public struct ProfileAccumulator: Sendable {
  private let kind: MailPatternKind
  private var seen = Set<SHA256.Digest>()
  private var totals: [LanguageGroup: [Pattern: Int]] = [:]
  private var messages: [LanguageGroup: Int] = [:]
  public private(set) var used = 0
  public private(set) var duplicates = 0
  public private(set) var clipped = 0

  public init(kind: MailPatternKind) { self.kind = kind }

  /// Conservative cut at the first attribution, forward, quoted line or signature.
  private static let tail = try! NSRegularExpression(pattern:
    #"(?im)^[ \t]*(?:[>|]|[-_]{2,}\s*$|[-_]*\s*(?:forwarded message|original message|weitergeleitete nachricht|message transféré|mensaje reenviado)|(?:from|von|sent|gesendet|de|da|to|an|subject|betreff):|(?:on|am|le|el|il) [^\n]{1,250}(?:wrote|schrieb|a écrit|escribió|ha scritto)\b|sent from my\b|von meinem\b|mit freundlichen grüßen\b|(?:best|kind|warm) regards\b|(?:best|regards|cheers|thanks|thank you|danke|vielen dank|lg|vg|mfg|(?:liebe|beste|viele|schöne) grüße)[,!.\s]*$)"#)

  public mutating func add(_ text: String, signature: String) {
    let sample = String(text.unicodeScalars.prefix(2400))
    var body = sample.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    body = String(AuthoredMailText.beforeQuotation(in: body))
    let sign = signature.trimmingCharacters(in: .whitespacesAndNewlines)
    if !sign.isEmpty, let cut = body.range(of: "\n" + sign) { body = String(body[..<cut.lowerBound]) }
    var features = Set<Pattern>()
    if let match = Self.tail.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
       let range = Range(match.range, in: body) {
      let close = body[range].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if kind == .writing {
        if close.hasPrefix("mit freund") || close.hasSuffix("regards") || close == "mfg" { features.insert(.formalClosing) }
        else if close.hasPrefix("thank") || close.contains("dank") { features.insert(.thanksClosing) }
        else if close.contains("grüße") || ["lg","vg","cheers","best"].contains(close.trimmingCharacters(in: .punctuationCharacters)) { features.insert(.warmClosing) }
      }
      body = String(body[..<range.lowerBound])
    }
    body = body.trimmingCharacters(in: .whitespacesAndNewlines)
    // Remove variable salutations, links, addresses and reference numbers before template matching.
    let greeting = #"(?i)^(?:hi|dear|hello|hey|hallo|liebe[rn]?|guten tag|sehr geehrte[rn]?)\b[^\n,!]{0,48}(?:[,!\n]|$)"#
    let canonical = body.replacingOccurrences(of: greeting, with: "", options: .regularExpression)
      .replacingOccurrences(of: #"\S*(?:@|://|\d)\S*"#, with: " ", options: .regularExpression)
      .lowercased().split { !$0.isLetter }.joined(separator: " ")
    guard canonical.count >= 12, canonical.contains(" ") else { return }
    guard seen.insert(SHA256.hash(data: Data(canonical.utf8))).inserted else { duplicates += 1; return }
    if text.unicodeScalars.count > 2400 { clipped += 1 }
    let lower = body.lowercased()
    let words = Set(lower.split { !$0.isLetter }.map(String.init))
    let group: LanguageGroup
    if kind == .mailbox {
      group = .incoming
      for (pattern, terms) in Pattern.topics where !words.isDisjoint(with: terms) { features.insert(pattern) }
      if body.contains("?") { features.insert(.question) }
    } else {
      switch NLLanguageRecognizer.dominantLanguage(for: body) {
      case .german: group = .german
      case .english: group = .english
      default: group = .other
      }
      func matches(_ regex: String) -> Bool { body.range(of: regex, options: .regularExpression) != nil }
      if matches(#"(?i)^hi\b"#) { features.insert(.greetingHi) }
      else if matches(#"(?i)^(hello|hallo)\b"#) { features.insert(.greetingHello) }
      else if matches(#"(?i)^dear\b"#) { features.insert(.greetingDear) }
      else if matches(#"(?i)^(guten tag|sehr geehrte)\w*\b"#) { features.insert(.greetingFormal) }
      else if matches(#"(?i)^(liebe[rn]?|hey|moin|servus)\b"#) { features.insert(.greetingInformal) }
      else { features.insert(.noStandardGreeting) }
      if matches(#"\b(Sie|Ihnen|Ihre[nmr]?)\b"#) { features.insert(.formalAddress) }
      if !words.isDisjoint(with: ["du","dir","dein","dich","ihr","euch"]) { features.insert(.familiarAddress) }
      if matches(#"(?i)\w['’](m|ll|re|ve|s|t|d)\b"#) { features.insert(.contractions) }
      if !words.isDisjoint(with: ["thanks","thank","danke","dank"]) { features.insert(.gratitude) }
      if matches(#"(?i)\b(please|could you|would you|bitte|könntest|könnten)\b"#) { features.insert(.politeRequest) }
      if matches(#"(?im)^(send|share|let me know|check|give|schick|sag|gib|prüf)\b"#) { features.insert(.directRequest) }
      if words.contains("i") || words.contains("ich") { features.insert(.firstPersonSingular) }
      if words.contains("we") || words.contains("wir") { features.insert(.firstPersonPlural) }
      if !words.isDisjoint(with: ["sorry","apologies","entschuldigung","leid"]) { features.insert(.apology) }
      if body.contains("!") { features.insert(.enthusiastic) }
      if !words.isDisjoint(with: ["hey","cool","great","super","awesome","klar"]) { features.insert(.conversational) }
      if body.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }) { features.insert(.emoji) }
      let length = body.split(whereSeparator: \.isWhitespace).count
      features.insert(length < 45 ? .brief : length < 120 ? .mediumLength : .detailed)
      if length <= 14 * max(1, body.filter({ ".!?".contains($0) }).count) { features.insert(.shortSentences) }
      if body.contains("\n\n") { features.insert(.multipleParagraphs) }
      if matches(#"(?m)^\s*(?:[-*•]|\d+[.)])\s"#) { features.insert(.lists) }
    }
    used += 1
    messages[group, default: 0] += 1
    for feature in features { totals[group, default: [:]][feature, default: 0] += 1 }
  }

  /// Suppress one-offs and small language groups. Serialization failure aborts the run.
  public func finish() throws -> ProfileDigest {
    var groups = [String: [String: Int]]()
    for (group, histogram) in totals {
      var counts = [String: Int]()
      for (pattern, count) in histogram where count >= 2 { counts[pattern.rawValue] = count }
      guard !counts.isEmpty else { continue }
      counts["messages"] = messages[group]
      groups[group.rawValue] = counts
    }
    guard !groups.isEmpty else { throw IntelligenceError.noEvidence }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    return try ProfileDigest(kind: kind, input: String(decoding: encoder.encode(groups), as: UTF8.self),
                             represented: groups.values.reduce(0) { $0 + ($1["messages"] ?? 0) })
  }
}

public struct ProfileDigest: Sendable {
  public let kind: MailPatternKind
  public let input: String
  public let represented: Int
  fileprivate init(kind: MailPatternKind, input: String, represented: Int) {
    self.kind = kind
    self.input = input
    self.represented = represented
  }
}
