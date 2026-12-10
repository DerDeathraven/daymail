import Foundation
import SQLite3

/// An owner-selected From mailbox or DNS domain. Rules apply across accounts.
public struct AnnoyanceRule: Hashable, Identifiable, Sendable {
  public enum Kind: String, CaseIterable, Codable, Sendable { case sender, domain }
  public let kind: Kind
  public let value: String
  public var id: String { value }

  public init(kind: Kind, value: String) throws {
    let candidate = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = kind == .sender ? Self.senderAddress(candidate) : Self.domain(candidate)
    guard let normalized else {
      throw StoreError(kind == .sender ? "Enter one sender email address." : "Enter a domain such as example.com.")
    }
    self.kind = kind
    self.value = normalized
  }

  /// Display names, Reply-To and text resembling another address do not establish a match.
  public static func senderAddress(_ raw: String) -> String? {
    guard !raw.contains(where: { $0.isNewline }), raw.utf8.count <= 4096 else { return nil }
    var mailbox = raw.trimmingCharacters(in: .whitespaces)
    if mailbox.last == ">", let start = mailbox.lastIndex(of: "<") {
      let name = mailbox[..<start].trimmingCharacters(in: .whitespaces)
      // Reject address lists and ambiguous unquoted extra angle addresses.
      var quoted = false, escaped = false
      for character in name {
        if escaped { escaped = false; continue }
        if quoted && character == "\\" { escaped = true; continue }
        if character == "\"" { quoted.toggle(); continue }
        if !quoted && "<>,".contains(character) { return nil }
      }
      guard !quoted && !escaped else { return nil }
      mailbox = mailbox[mailbox.index(after: start)..<mailbox.index(before: mailbox.endIndex)]
        .trimmingCharacters(in: .whitespaces)
    }
    guard let at = mailbox.lastIndex(of: "@"), let host = domain(String(mailbox[mailbox.index(after: at)...])) else { return nil }
    let local = mailbox[..<at]
    let atom = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "!#$%&'*+-/=?^_`{|}~."))
    guard !local.isEmpty, local.utf8.count <= 64, local.first != ".", local.last != ".",
          !local.contains(".."), local.unicodeScalars.allSatisfy(atom.contains) else { return nil }
    return local.lowercased() + "@" + host
  }

  private static func domain(_ raw: String) -> String? {
    var name = raw.lowercased()
    if name.last == "." { name.removeLast() }
    let alphabet = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
    guard name.utf8.count <= 253, name.unicodeScalars.allSatisfy(alphabet.contains),
          let host = URL(string: "https://" + name)?.host(percentEncoded: false), !host.isEmpty else { return nil }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard host.utf8.count <= 253, labels.count > 1, labels.allSatisfy({
      (1...63).contains($0.utf8.count) && $0.first != "-" && $0.last != "-"
        && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }) else { return nil }
    return host
  }

  public func matches(sender: String) -> Bool {
    guard let address = Self.senderAddress(sender) else { return false }
    if kind == .sender { return address == value }
    let domain = address.split(separator: "@").last!
    return domain == value || domain.hasSuffix("." + value)
  }

  /// Use the actual From host. Its parent can be a different company or a hosting service.
  /// Providers that deliver for unrelated senders must be scoped to one mailbox.
  public static func forUnsubscribe(from: String) throws -> Self {
    guard let address = senderAddress(from), let host = address.split(separator: "@").last else {
      throw StoreError("The message needs one valid From address to identify the sender.")
    }
    let domain = String(host)
    let shared = sharedSenderDomains.contains { domain == $0 || domain.hasSuffix("." + $0) }
    return try Self(kind: shared ? .sender : .domain, value: shared ? address : domain)
  }

  private static let sharedSenderDomains: Set<String> = [
    "aol.com", "comcast.net", "fastmail.com", "gmail.com", "gmx.at", "gmx.ch", "gmx.com",
    "gmx.de", "gmx.net", "googlemail.com", "hotmail.co.uk", "hotmail.com", "hotmail.de",
    "icloud.com", "live.com", "live.de", "mac.com", "mail.com", "me.com", "msn.com",
    "outlook.com", "outlook.de", "pm.me", "proton.me", "protonmail.com", "t-online.de",
    "web.de", "yahoo.co.jp", "yahoo.co.uk", "yahoo.com", "yahoo.de", "ymail.com",
    "amazonses.com", "beehiiv.com", "brevo.com", "campaign-archive.com", "campaignmonitor.com",
    "ccsend.com", "convertkit.com", "groups.io", "googlegroups.com", "hubspotemail.net",
    "kit.com", "list-manage.com", "mailchimp.com", "mailchimpapp.com",
    "mailchimpapp.net", "mailgun.org", "mailerlite.com", "mcsv.net", "mcdlv.net", "rsgsv.net",
    "sendgrid.net", "sendinblue.com", "substack.com",
  ]
}

public enum AnnoyanceDisposition: Int, Sendable { case none, held, important }

extension MessageStore {
  public func annoyanceRules() throws -> [AnnoyanceRule] {
    try db.query("SELECT kind, value FROM annoyance_rules ORDER BY value", []) {
      guard let kind = AnnoyanceRule.Kind(rawValue: string($0, 0)) else {
        throw StoreError("Unknown Annoyance List rule.")
      }
      return try AnnoyanceRule(kind: kind, value: string($0, 1))
    }
  }

  public func addAnnoyanceRule(_ rule: AnnoyanceRule) throws {
    try db.transaction { try insertAnnoyanceRule(rule) }
  }

  public func addAnnoyanceRule(_ rule: AnnoyanceRule, recording change: JournalChange) throws {
    try db.transaction {
      try insertAnnoyanceRule(rule)
      try applyJournalChange(change)
    }
  }

  private func insertAnnoyanceRule(_ rule: AnnoyanceRule) throws {
    try db.run("INSERT OR IGNORE INTO annoyance_rules(kind,value) VALUES(?,?)",
               [.text(rule.kind.rawValue), .text(rule.value)])
    guard sqlite3_changes(db.handle) == 1 else { return }
    // Parse each distinct existing From once, when the owner edits the list.
    let senders = try db.query("SELECT DISTINCT sender FROM messages", []) { string($0, 0) }
    let matches = senders.filter { rule.matches(sender: $0) }
    let json = String(decoding: try JSONEncoder().encode(matches), as: UTF8.self)
    try db.run("""
      INSERT INTO annoyance_matches(message_id,rule) SELECT id,? FROM messages
      WHERE sender IN (SELECT value FROM json_each(?))
      """, [.text(rule.id), .text(json)])
  }

  public func removeAnnoyanceRule(_ id: String) throws {
    try db.run("DELETE FROM annoyance_rules WHERE value=?", [.text(id)])
  }

  func indexAnnoyanceRules(id: String, sender: String) throws {
    guard try hasAnnoyanceRules(), let address = AnnoyanceRule.senderAddress(sender),
          let separator = address.lastIndex(of: "@") else { return }
    // Both exact-mailbox and DNS-label suffix lookups use the rule table's primary key.
    var keys: [Cell] = [.text(address)]
    var domain = address[address.index(after: separator)...]
    while let dot = domain.firstIndex(of: ".") {
      keys.append(.text(String(domain)))
      domain = domain[domain.index(after: dot)...]
    }
    let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
    try db.run("""
      INSERT INTO annoyance_matches(message_id,rule) SELECT ?,value FROM annoyance_rules
      WHERE value IN (\(placeholders))
      """, [.text(id)] + keys)
  }

  func hasAnnoyanceRules() throws -> Bool {
    try !db.query("SELECT 1 FROM annoyance_rules LIMIT 1", []) { _ in true }.isEmpty
  }
}
