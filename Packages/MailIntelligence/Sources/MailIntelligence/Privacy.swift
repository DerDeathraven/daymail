import Foundation
import NaturalLanguage

/// The network transport accepts only requests built here. Raw mail, app identifiers, private
/// host labels, binaries and arbitrary strings from the redaction model have no path to the wire.
public struct SanitizedAnalysisRequest: Sendable {
  public let body: Data
  public let model: String
  public let maxOutput: Int
  fileprivate init(body: Data, model: String, maxOutput: Int) {
    self.body = body
    self.model = model
    self.maxOutput = maxOutput
  }
}
public struct SanitizedCodexRequest: Sendable {
  public let stdin: Data
  public let schema: Data
  fileprivate init(stdin: Data, schema: Data) {
    self.stdin = stdin
    self.schema = schema
  }
}

// The digest has no public initializer. Its only source is the closed category counter.
extension ProfileDigest {
  func apiRequest(model: String) throws -> SanitizedAnalysisRequest {
    let object: [String: Any] = [
      "model": model, "service_tier": "default", "store": false, "tools": [], "instructions": instructions,
      "input": input, "max_output_tokens": 1600, "reasoning": ["effort": "medium"],
      "text": ["format": ["type": "json_schema", "name": "mail_profile", "strict": true, "schema": schema]],
    ]
    return .init(body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                 model: model, maxOutput: 1600)
  }

  func codexRequest() throws -> SanitizedCodexRequest {
    .init(stdin: Data((instructions + "\n\nSupplied data (JSON):\n" + input).utf8),
          schema: try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]))
  }
}

/// Only PrivacyFilter can construct these validated fields. Each transport adds its own framing.
struct SanitizedMailInput {
  fileprivate let task: AITask
  fileprivate let input: String

  func apiRequest(model: String) throws -> SanitizedAnalysisRequest {
    let maxOutput = 1200
    let object: [String: Any] = [
      "model": model, "service_tier": "default", "store": false, "tools": [], "instructions": task.instructions,
      "input": input, "max_output_tokens": maxOutput, "reasoning": ["effort": "medium"],
      "text": ["format": ["type": "json_schema", "name": "mail_result", "strict": true, "schema": task.schema]],
    ]
    return .init(body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                 model: model, maxOutput: maxOutput)
  }

  func codexRequest() throws -> SanitizedCodexRequest {
    let stdin = Data((task.instructions + "\n\nSupplied data (JSON):\n" + input).utf8)
    return .init(stdin: stdin, schema: try JSONSerialization.data(withJSONObject: task.schema, options: [.sortedKeys]))
  }
}

struct PrivacyFilter {
  // Free text is reduced to an English/German vocabulary after entity removal. A redactor
  // miss cannot forward an arbitrary name, ID, URL component, or secret in model output.
  private static let words = Set(
    """
    a an the this that my your this is it from to in on at for and or with without of do does did have has had as by was were are not never no yes why which what who where when how can should must will need needs please requested reply respond requires action important urgent deadline today tomorrow yesterday overdue pending confirmed cancelled delayed upcoming due before after within expired immediately update verify verification unexpected suspicious invalid link links payment bank transfer invoice receipt delivery shipment shipped parcel appointment meeting invitation event calendar reminder subscription renewal newsletter digest offers promotion discount unsubscribe marketing order refund amount balance charge account password login credentials code secure security identity fraud scam phishing spam legitimate personal support service contract information report review documents document attachment attached file download required confirmation work project task assignment question request change changed new last latest next week month day days notice customer sender team message summarize summary find messages about list show tell me all open paid unpaid received sent payment approve approved reject access records ticket reservation booking bill purchase statement confirmation authentication authorize failed pass failed click clicking sign in phone call soon reminder claim fee schedule interview quote offer delivery respond follow up support
    der die das ein eine einer einem einen und oder ist sind war mit ohne von aus für in im am auf an zu zur zum ich du sie wir mein meine meine ihr ihre dieser diese dieses kein keine nicht nie ja nein warum welche welcher welches was wer wo wann wie bitte heute morgen gestern dringend wichtig fällig überfällig sofort bis vor nach woche monat tag tage letzte letzten nächste nächsten neu neue neuer antwort antworten rückmeldung erforderlich aktion aufgabe frist anfrage bestätigung bestätigen storniert verschoben zahlung zahlungen überweisung bank rechnung rechnungen beleg quittung lieferung versand paket termin termine einladung erinnerung vertrag abo verlängerung angebot angebote rabatt abbestellen werbung bestellung erstattung betrag konto passwort anmeldung zugangsdaten sicherheit identität betrug verdächtig unerwartet dokument dokumente anhang anhänge datei herunterladen kunde kunden absender nachricht nachrichten zusammenfassung zusammenfassen finde zeige alle bezahlt unbezahlt erhalten gesendet offen offene projekt arbeit prüfen aktualisierung rückfrage mitteilung besprechung gebühr buchung reservierung genehmigung autorisierung fehlgeschlagen öffnen klicken ruf zurück letzte neuesten bezüglich
    """.split(whereSeparator: \.isWhitespace).map(String.init))
  // Match whole email addresses, URI components, credential assignments, identifiers and
  // numbers before tokenizing. This also removes the values of human-readable secrets.
  private static let masks = [
    #"(?i)\b(?:https?://|www\.)\S+|[\w.%+\-]+@[\w.\-]+"#,
    #"(?im)\b(?:password|passwort|secret|token|key|pin|kennwort|code|iban|api[-_ ]?key)\s*[:=]\s*[^\n;,]+"#,
    #"\b[\p{L}\p{N}_.+-]*[\p{N}_][\p{L}\p{N}_.+-]*\b|\b[\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)+\b"#,
  ].map { try! NSRegularExpression(pattern: $0) }
  private static let writingWords: Set<String> = Set("""
    rewrite revise shorter shorten longer concise brief warmer warm friendly friendlier formal informal professional polite direct tone style clarify ask thank thanks include remove add keep mention offer propose english german monday tuesday wednesday thursday friday saturday sunday
    neuformulieren umformulieren kürzer kürzen länger knapp kurz wärmer herzlich freundlicher freundlich formell informell sachlich höflich direkt ton stil fragen danke danken ergänzen entfernen erwähnen behalten anbieten vorschlagen englisch deutsch montag dienstag mittwoch donnerstag freitag samstag sonntag
    """.split(whereSeparator: \.isWhitespace).map(String.init))
  // Keep the action and subject of a recruiting message intelligible after redaction.
  // Only Codex reply evidence uses these generic terms. Names and identifiers are masked first.
  private static let recruitingWords = Set("""
    job jobs role roles position positions opening openings opportunity opportunities hiring hire hires hired recruitment recruiter recruiting candidate candidates applicant applicants application applications apply applying applied invites invited interested interest details company employer employment experience fit skills founding engineering engineer engineers product design software remote hybrid onsite salary compensation cost costs free more discuss discussion share learn description responsibilities steps
    job jobs stelle stellen stellenangebot stellenangebote position positionen rolle rollen arbeitgeber unternehmen bewerbung bewerbungen bewerben bewirbt beworben bewerber bewerberin kandidat kandidatin einstellen einstellung interesse interessiert einzelheiten details erfahrung eignung fähigkeiten entwicklung entwickler entwicklerin software produkt design remote hybrid gehalt vergütung kosten kostenlos gebühren mehr besprechen aufgaben beschreibung schritte
    """.split(whereSeparator: \.isWhitespace).map(String.init))
  static func safeText(_ source: String, aliases: Set<String> = [], writing: Bool = false,
                       replyEvidence: Bool = false) -> String {
    var text = source.precomposedStringWithCanonicalMapping
    for regex in masks {
      text = regex.stringByReplacingMatches(
        in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }
    let tagger = NLTagger(tagSchemes: [.nameType])
    tagger.string = text
    var ranges: [Range<String.Index>] = []
    tagger.enumerateTags(
      in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
      options: [.joinNames, .omitWhitespace, .omitPunctuation]
    ) { tag, range in
      if [.personalName, .placeName, .organizationName].contains(tag) { ranges.append(range) }
      return true
    }
    for range in ranges.reversed() { text.replaceSubrange(range, with: " ") }
    return text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init).filter {
      words.contains($0) || aliases.contains($0) || (writing && writingWords.contains($0))
        || (replyEvidence && recruitingWords.contains($0))
    }.prefix(1800).joined(separator: " ")
  }
  private static let suffixes: Set<String> = {
    guard let url = Bundle.module.url(forResource: "public_suffix_list", withExtension: "dat"),
      let rules = try? String(contentsOf: url, encoding: .utf8)
    else { return [] }
    let icann = rules.components(separatedBy: "// ===END ICANN DOMAINS===")[0]
    return Set(
      icann.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("//") }.map(String.init))
  }()
  static func domain(_ host: String) -> String? {
    let parts = host.lowercased().split(separator: ".").map(String.init)
    guard parts.count >= 2,
      parts.allSatisfy({
        !$0.isEmpty && $0.count <= 63
          && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
      }), suffixes.contains(parts.last!)
    else { return nil }
    var length = 1
    for i in 1...parts.count {
      let suffix = parts.suffix(i).joined(separator: ".")
      if suffixes.contains("!" + suffix) {
        length = i - 1
        break
      }
      if suffixes.contains(suffix)
        || (i > 1 && suffixes.contains("*." + parts.suffix(i - 1).joined(separator: ".")))
      {
        length = i
      }
    }
    guard parts.count > length else { return nil }
    return parts.suffix(length + 1).joined(separator: ".")
  }
  static func domains(in message: PreparedEvidence) -> [String] {
    let source = String((message.subject + "\n" + message.body).prefix(14000))
    var domains = Set((message.linkHosts ?? []).compactMap(Self.domain))
    let email = message.sender.split(separator: "@").last.map(String.init) ?? ""
    if message.sender.contains("@"),
      let domain = domain(
        String(email.prefix(while: { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" })))
    {
      domains.insert(domain)
    }
    let regex = try! NSRegularExpression(pattern: #"(?i)https?://[^\s<>\"']+"#)
    for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)).prefix(
      12)
    {
      if let range = Range(match.range, in: source),
        let host = URLComponents(string: String(source[range]))?.host, let domain = domain(host)
      {
        domains.insert(domain)
      }
    }
    return domains.sorted()
  }
  /// Redaction must return exactly the excerpts we asked it to sanitize, identified only by ordinal.
  struct Redacted: Codable {
    let excerpts: [String]
    let question: String
    var replyContext: ReplyContext? = nil
    var ownerContext: String? = nil

    static let excerptPlaceholder = "Anonymized excerpt for message reference"
    static let fieldPlaceholder = "Anonymized text for this field"
    static let ownerPlaceholder = "Anonymized owner guidance"

    var containsReplyPlaceholder: Bool {
      var strings = excerpts
      if let ownerContext { strings.append(ownerContext) }
      if let replyContext {
        strings += [replyContext.draftBody, replyContext.instruction]
        strings += replyContext.turns.flatMap { [$0.body, $0.instruction] }
      }
      return strings.contains { text in
        [Self.excerptPlaceholder, Self.fieldPlaceholder, Self.ownerPlaceholder]
          .contains(where: text.localizedCaseInsensitiveContains)
      }
    }
  }
  static func prepare(
    redacted: Redacted, originals: [PreparedEvidence], aliases: Set<String>, task: AITask,
    mode: AIMode, ownerContext: String? = nil, replyContext: ReplyContext? = nil
  ) throws -> SanitizedMailInput {
    guard redacted.excerpts.count == originals.count, !originals.isEmpty else {
      throw IntelligenceError.unsafe
    }
    let anonymizedReply = mode == .codex && task == .reply
    if anonymizedReply && redacted.containsReplyPlaceholder { throw IntelligenceError.unsafe }
    let excerpts: [[String: Any]] = try zip(redacted.excerpts, originals).map { excerpt, original in
      let content = safeText(excerpt, aliases: aliases, replyEvidence: anonymizedReply)
      if anonymizedReply && content.isEmpty { throw IntelligenceError.unsafe }
      var fields: [String: Any] = [
        "reference": original.reference, "content": content,
        "signals": original.signals, "incomplete": original.incomplete,
      ]
      if task == .emailRecap {
        fields["replyAuthor"] = original.replyAuthor?.rawValue
      } else if !anonymizedReply && original.savedNoteKind == nil {
        fields["domains"] = domains(in: original)
      }
      if task == .reply {
        fields["replyAuthor"] = original.replyAuthor?.rawValue
        fields["isReplyTarget"] = original.isReplyTarget
        fields["savedNoteKind"] = original.savedNoteKind?.rawValue
        fields["sourceAuthor"] = original.sourceAuthor?.rawValue
      }
      return fields
    }
    let question = anonymizedReply ? "" : safeText(redacted.question, aliases: aliases)
    guard excerpts.contains(where: { !(($0["content"] as? String) ?? "").isEmpty }),
      task != .question || !question.isEmpty
    else { throw IntelligenceError.unsafe }
    var fields: [String: Any] = ["question": question, "messages": excerpts]
    // Account context is private too. Never append its raw text to cloud instructions.
    // Keep it separate from email evidence and the redactor's untrusted output.
    if task != .question, let ownerContext {
      // Triage combines two individually bounded prompts plus their field labels.
      let limit = task == .triage ? IntelligenceEngine.basePromptLimit * 2 + 64 : IntelligenceEngine.basePromptLimit
      let context: String
      if anonymizedReply {
        guard let anonymized = redacted.ownerContext else { throw IntelligenceError.unsafe }
        context = anonymized
      } else {
        context = ownerContext
      }
      let safeContext = safeText(String(context.prefix(limit)), aliases: aliases, writing: task == .reply)
      if anonymizedReply && safeContext.isEmpty { throw IntelligenceError.unsafe }
      if !safeContext.isEmpty { fields["ownerContext"] = safeContext }
    }
    if task == .reply, let replyContext {
      guard let redactedContext = redacted.replyContext,
            redactedContext.turns.count == replyContext.turns.count else { throw IntelligenceError.unsafe }
      let safe = redactedContext.mapText { safeText($0, aliases: aliases, writing: true) }
      // An omitted refinement could turn an old candidate into an apparently successful revision.
      func matchesPresence(_ original: String, _ filtered: String) -> Bool {
        original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == filtered.isEmpty
      }
      guard matchesPresence(replyContext.instruction, safe.instruction),
            matchesPresence(replyContext.draftBody, safe.draftBody),
            zip(replyContext.turns, safe.turns).allSatisfy({ original, filtered in
              matchesPresence(original.instruction, filtered.instruction) && matchesPresence(original.body, filtered.body)
            }) else { throw IntelligenceError.unsafe }
      fields["replyContext"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(safe))
    }
    let context = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    return .init(task: task, input: String(decoding: context, as: UTF8.self))
  }
}

/// One ephemeral map per request. Aliases can travel, original identifiers cannot.
struct RequestAliases {
  private var replacements: [String: String] = [:]
  var permitted: Set<String> { Set(replacements.values) }
  private mutating func alias(_ original: String) -> String {
    let normalized = original.lowercased()
    if let existing = replacements[normalized] { return existing }
    guard replacements.count < 26 else { return "participant" }
    let letter = Character(UnicodeScalar(97 + replacements.count)!)
    let value = "participant" + String(letter)
    replacements[normalized] = value
    return value
  }
  mutating func mask(_ original: String) -> String {
    var text = original
    let regex = try! NSRegularExpression(pattern: #"(?i)[\w.%+\-]+@[\w.\-]+"#)
    for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
      if let range = Range(match.range, in: text) {
        let replacement = alias(String(text[range]))
        text.replaceSubrange(range, with: replacement)
      }
    }
    let tagger = NLTagger(tagSchemes: [.nameType])
    tagger.string = text
    var names: [Range<String.Index>] = []
    tagger.enumerateTags(
      in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
      options: [.joinNames, .omitWhitespace]
    ) { tag, span in
      if tag == .personalName { names.append(span) }
      return true
    }
    for range in names.reversed() {
      let replacement = alias(String(text[range]))
      text.replaceSubrange(range, with: replacement)
    }
    return text
  }
}
