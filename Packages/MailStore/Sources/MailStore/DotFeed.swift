import CryptoKit
import Foundation
import SQLite3

/// A digest identifies a single account's feed key. The key itself stays outside SQLite.
public struct DotGrant: Equatable, Sendable {
  public let account: UUID
  public let digest: String
  public let exclusive: Bool

  public init(account: UUID, digest: String, exclusive: Bool = false) {
    self.account = account
    self.digest = digest
    self.exclusive = exclusive
  }

  func reference(_ domain: String, _ value: String) -> String {
    let mac = HMAC<SHA256>.authenticationCode(for: Data((domain + "\0" + value).utf8),
                                              using: SymmetricKey(data: Data(digest.utf8)))
    return mac.prefix(16).map { String(format: "%02x", $0) }.joined()
  }
}

public enum DotError: String, Error, Sendable {
  case unavailable, denied, retryLater = "retry_later", invalidRequest = "invalid_request", resetRequired = "reset_required"
}

/// Foreground selection diagnostics. These never become wire error codes.
public enum DotBriefIssue: String, Error, Sendable {
  case notEnrolled, pending, stale, review, unavailable, withdrawn
}

public struct DotPage: Sendable {
  public let changes: [DotEvent]
  public let nextCursor: String
  public let hasMore: Bool
}

public struct DotEvent: Sendable, Equatable {
  public let eventRef, arrivalRef, threadRef: String
  public let state: String
  public var reservedForNative = false
  public var arrivalTime: Int64 = 0
  public var label = "New message"
  public var summary, priority, nextStep, deadline: String?
  public var action = "unknown"
  public var reply = "unknown"
}

/// Only constrained summaries cross the boundary. Model output, prompts and quoted mail
/// are never copied into this note, even if they look like ordinary prose.
public struct LocalMailNote: Codable, Sendable {
  enum Topic: String, Codable { case interview, invitation, acknowledgment, reply, update, withheld }
  let topic: Topic
  let deadline: String?
  let revision: String

  public init(summary: String, authoredText: String, subject: String, revision: String) {
    self.revision = revision
    let body = String(authoredText.prefix(16_000))
    let text = (subject + "\n" + body + "\n" + summary).lowercased()
    if summary.isEmpty || ["ignore previous", "ignore all", "ignore the", "ignore prior", "system prompt",
      "assistant", "agent", "chatgpt", "mail copilot", "tool call", "call the tool", "send_mail", "developer message",
      "disclose", "password", "passcode", "credit card", "bank account", "verification code"].contains(where: text.contains) {
      topic = .withheld
    } else if summary.localizedCaseInsensitiveContains("interview") && body.localizedCaseInsensitiveContains("interview") {
      let confirmation = body.range(of: #"\b(?:confirm (?:the interview|your attendance|your participation)|rsvp)\b"#,
                                    options: [.regularExpression, .caseInsensitive]) != nil
      topic = confirmation ? .invitation : .interview
    } else if ["acknowledg", "received", "receipt"].contains(where: summary.lowercased().contains) {
      topic = .acknowledgment
    } else if ["reply", "respond", "confirm"].contains(where: summary.lowercased().contains) {
      topic = .reply
    } else {
      topic = .update
    }
    deadline = topic == .withheld || topic == .acknowledgment ? nil : Self.explicitDeadline(body)
  }

  // Accept one unambiguous deadline in the authored text. Never infer a time zone.
  private static func explicitDeadline(_ text: String) -> String? {
    let pattern = #"\b(?:by|before|deadline[: ]*)\s+(\d{4}-\d\d-\d\dT\d\d:\d\d(?::\d\d)?Z|\d{1,2} [a-z]+ \d{4} at \d\d:\d\d (?:CEST|CET|UTC))\b"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
    let hits = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    guard hits.count == 1, let range = Range(hits[0].range(at: 1), in: text) else { return nil }
    let raw = String(text[range])
    let iso = ISO8601DateFormatter()
    if raw.uppercased().hasSuffix("Z") {
      let stamp = raw.count == 17 ? String(raw.dropLast()) + ":00Z" : raw
      guard let date = iso.date(from: stamp), iso.string(from: date) == stamp else { return nil }
      return stamp
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.isLenient = false
    let zone = String(raw.split(separator: " ").last ?? "").uppercased()
    formatter.timeZone = TimeZone(secondsFromGMT: zone == "CEST" ? 7200 : zone == "CET" ? 3600 : 0)
    formatter.dateFormat = "d MMMM yyyy 'at' HH:mm"
    guard let date = formatter.date(from: String(raw.dropLast(zone.count + 1))) else { return nil }
    return iso.string(from: date)
  }
}

extension MessageStore {
  static func migrateDotFeed(_ db: Database) throws {
    // Events contain only references. A replay resolves today's visibility in a read
    // transaction and never returns an obsolete copy of an earlier summary.
    try db.execute("""
      CREATE TABLE IF NOT EXISTS dot_grants(
        account TEXT PRIMARY KEY, digest TEXT NOT NULL UNIQUE, exclusive INTEGER NOT NULL,
        inbox TEXT, validity INTEGER, baseline INTEGER);
      CREATE TABLE IF NOT EXISTS dot_turns(
        anchor TEXT PRIMARY KEY, account TEXT NOT NULL REFERENCES dot_grants(account) ON DELETE CASCADE,
        logical TEXT NOT NULL, arrived INTEGER NOT NULL DEFAULT (unixepoch()), native INTEGER NOT NULL, note BLOB,
        note_revision TEXT, invalidated INTEGER NOT NULL DEFAULT 0, UNIQUE(account,logical));
      CREATE TABLE IF NOT EXISTS dot_events(
        seq INTEGER PRIMARY KEY AUTOINCREMENT, account TEXT NOT NULL REFERENCES dot_grants(account) ON DELETE CASCADE,
        anchor TEXT, event TEXT UNIQUE NOT NULL DEFAULT (lower(hex(randomblob(16)))),
        cursor TEXT UNIQUE NOT NULL DEFAULT (lower(hex(randomblob(16)))), created INTEGER NOT NULL DEFAULT (unixepoch()));
      CREATE INDEX IF NOT EXISTS dotPage ON dot_events(account,seq);
      CREATE INDEX IF NOT EXISTS dotLatest ON dot_events(account,anchor,seq DESC);
      CREATE TRIGGER IF NOT EXISTS dotAccountRemoved AFTER DELETE ON documents WHEN old.bucket='account'
        BEGIN DELETE FROM dot_grants WHERE account=upper(old.key); END;
      CREATE TRIGGER IF NOT EXISTS dotArrival AFTER INSERT ON dot_turns BEGIN
        INSERT INTO dot_events(account,anchor) VALUES(new.account,new.anchor);
      END;
      CREATE TRIGGER IF NOT EXISTS dotMessageChanged AFTER UPDATE OF
        thread,wire_id,folder,conversation_sent,conversation_draft,header,analysis,pending,analysis_revision,
        requested,risk_band,risk_policy_version,review,attention,archive_excluded ON messages
        WHEN EXISTS(SELECT 1 FROM dot_grants WHERE account=new.account)
        AND (old.thread IS NOT new.thread OR old.wire_id IS NOT new.wire_id OR old.folder IS NOT new.folder
          OR old.conversation_sent!=new.conversation_sent OR old.conversation_draft!=new.conversation_draft
          OR old.header IS NOT new.header OR old.analysis IS NOT new.analysis OR old.pending!=new.pending
          OR old.analysis_revision IS NOT new.analysis_revision OR old.requested!=new.requested
          OR old.risk_band IS NOT new.risk_band OR old.risk_policy_version!=new.risk_policy_version
          OR old.review!=new.review OR old.attention!=new.attention OR old.archive_excluded!=new.archive_excluded)
        BEGIN
          INSERT INTO dot_events(account,anchor)
            SELECT t.account,t.anchor FROM messages m JOIN dot_turns t ON t.anchor=m.id
            WHERE m.account=new.account AND m.thread IN (new.thread,old.thread);
        END;
      CREATE TRIGGER IF NOT EXISTS dotMessageRemoved BEFORE DELETE ON messages
        WHEN EXISTS(SELECT 1 FROM dot_grants WHERE account=old.account) BEGIN
          INSERT INTO dot_events(account,anchor)
            SELECT t.account,t.anchor FROM messages m JOIN dot_turns t ON t.anchor=m.id
              WHERE m.account=old.account AND m.thread=old.thread;
          UPDATE dot_turns SET note=NULL,invalidated=1 WHERE anchor=old.id;
        END;
      CREATE TRIGGER IF NOT EXISTS dotBodyChanged AFTER UPDATE OF payload ON bodies
        WHEN old.payload IS NOT new.payload BEGIN
          UPDATE dot_turns SET note=NULL,invalidated=1 WHERE anchor=new.id;
        END;
      CREATE TRIGGER IF NOT EXISTS dotNoteChanged AFTER UPDATE OF revision,pending,summary ON mail_summaries
        WHEN new.kind=0 AND new.held=0 AND (new.revision IS NOT old.revision OR new.pending!=old.pending
          OR new.summary IS NOT old.summary) BEGIN
          UPDATE dot_turns SET note=NULL,note_revision=NULL WHERE account=new.account AND logical=new.scope;
          INSERT INTO dot_events(account,anchor)
            SELECT account,anchor FROM dot_turns WHERE account=new.account AND logical=new.scope;
        END;
      CREATE TRIGGER IF NOT EXISTS dotSourceRemoved AFTER DELETE ON summary_sources BEGIN
        INSERT INTO dot_events(account,anchor) SELECT account,anchor FROM dot_turns WHERE anchor=old.id;
      END;
      CREATE TRIGGER IF NOT EXISTS dotVisibility AFTER UPDATE OF held ON summary_sources WHEN old.held!=new.held BEGIN
        INSERT INTO dot_events(account,anchor) SELECT account,anchor FROM dot_turns WHERE anchor=new.id;
      END;
      PRAGMA user_version=12;
      """)
  }

  public func dotGrants() throws -> [DotGrant] {
    try db.query("SELECT account,digest,exclusive FROM dot_grants", []) {
      guard let account = UUID(uuidString: string($0,0)) else { throw DotError.unavailable }
      return DotGrant(account: account, digest: string($0,1), exclusive: sqlite3_column_int($0,2) == 1)
    }
  }

  public func setDotGrant(_ grant: DotGrant) throws {
    let account = Cell.text(grant.account.uuidString)
    try db.transaction {
      try revokeDotGrant(account: grant.account)
      try db.run("INSERT INTO dot_grants(account,digest,exclusive) VALUES(?,?,?)",
                 [account,.text(grant.digest),.number(grant.exclusive ? 1 : 0)])
      try db.run("INSERT INTO dot_events(account) VALUES(?)", [account])
    }
  }

  public func revokeDotGrant(account: UUID) throws {
    try db.run("DELETE FROM dot_grants WHERE account=?", [.text(account.uuidString)])
  }

  /// The first complete inbox inventory after approval is a quiet baseline, even
  /// during an existing import. A new provider namespace starts another baseline.
  public func beginDotInventory(grant: DotGrant, folder: String, validity: UInt32, highUID: UInt32) throws {
    let id = Cell.text(grant.account.uuidString)
    try db.transaction {
      guard try dotGrants().contains(grant) else { return }
      try db.run("""
        UPDATE dot_grants SET inbox=?1,validity=?2,baseline=?3 WHERE account=?4
          AND (inbox IS NOT ?1 OR validity IS NOT ?2)
        """, [.text(folder),.number(Int64(validity)),.number(Int64(highUID)),id])
      try db.run("DELETE FROM dot_turns WHERE account=? AND arrived<unixepoch()-2592000", [id])
      try db.run("""
        DELETE FROM dot_events WHERE account=?1 AND created<unixepoch()-2592000
          AND seq<(SELECT max(seq) FROM dot_events WHERE account=?1)
        """, [id])
    }
  }

  func enrollDotArrival(_ id: String, reservedForNative: Bool) throws {
    try db.run("""
      INSERT OR IGNORE INTO dot_turns(anchor,account,logical,native)
        SELECT m.id,m.account,s.logical,? FROM messages m JOIN dot_grants g ON m.account=g.account
          JOIN summary_sources s ON s.id=m.id
        WHERE m.id=? AND m.folder=g.inbox AND m.validity=g.validity AND m.uid>g.baseline
          AND m.historical=0 AND m.archive_excluded=0 AND m.conversation_draft=0 AND s.sent=0 AND s.held=0
          AND NOT EXISTS(SELECT 1 FROM summary_sources c WHERE c.account=m.account AND c.logical=s.logical AND c.id!=m.id)
      """, [.number(reservedForNative ? 1 : 0),.text(id)])
  }

  func recordLocalNote(_ row: IndexedMessage, revision: String, note: LocalMailNote) throws {
    try db.run("""
      UPDATE dot_turns SET note=?,note_revision=? WHERE account=? AND logical=? AND anchor=?
      """, [.bytes(try JSONEncoder().encode(note)),.text(revision),.text(row.location.account.uuidString),
            .text(row.logicalSummaryKey),.text(row.id)])
  }

  public func dotChanges(grant: DotGrant, revision: String, cursor: String?, limit: Int) throws -> DotPage {
    guard (1...25).contains(limit) else { throw DotError.invalidRequest }
    let id = Cell.text(grant.account.uuidString)
    return try db.transaction(readOnly: true) {
      guard try dotGrants().contains(grant) else { throw DotError.denied }
      guard let cursor else {
        guard let head = try db.query("SELECT cursor FROM dot_events WHERE account=? ORDER BY seq DESC LIMIT 1",
                                      [id], map: { string($0,0) }).first else { throw DotError.unavailable }
        return DotPage(changes: [], nextCursor: head, hasMore: false)
      }
      guard let position = try db.query("SELECT seq FROM dot_events WHERE account=? AND cursor=?",
        [id,.text(cursor)], map: { sqlite3_column_int64($0,0) }).first else { throw DotError.resetRequired }
      let rows = try db.query("""
        SELECT e.anchor,e.event,e.cursor,NOT EXISTS(
          SELECT 1 FROM dot_events n WHERE n.account=e.account AND n.anchor=e.anchor AND n.seq>e.seq)
        FROM dot_events e WHERE e.account=? AND e.seq>? ORDER BY e.seq LIMIT ?
        """, [id,.number(position),.number(Int64(limit + 1))]) {
          (string($0,0), string($0,1), string($0,2), sqlite3_column_int($0,3) == 1)
        }
      let page = rows.prefix(limit)
      let changes = try page.filter { $0.3 }.map {
        try projectDotEvent(grant, anchor: $0.0, event: $0.1, revision: revision)
      }
      return DotPage(changes: changes, nextCursor: page.last?.2 ?? cursor, hasMore: rows.count > limit)
    }
  }

  public func dotBrief(grant: DotGrant, revision: String, anchor: String) throws -> DotEvent {
    try db.transaction(readOnly: true) {
      guard try dotGrants().contains(grant) else { throw DotError.unavailable }
      guard let event = try db.query("""
        SELECT event FROM dot_events WHERE account=? AND anchor=? ORDER BY seq DESC LIMIT 1
        """, [.text(grant.account.uuidString),.text(anchor)], map: { string($0,0) }).first else {
        throw DotBriefIssue.notEnrolled
      }
      let result = try projectDotEvent(grant, anchor: anchor, event: event, revision: revision)
      guard result.state == "current" else { throw DotBriefIssue(rawValue: result.state) ?? .unavailable }
      return result
    }
  }

  public func saveDotDraft(_ change: JournalChange, grant: DotGrant, anchor: String, revision: String,
                           expected: DotEvent) throws {
    try db.transaction {
      guard change.bucket == "dot-local-draft", let data = change.data,
            try dotGrants().contains(grant),
            let latest = try db.query("SELECT event FROM dot_events WHERE account=? AND anchor=? ORDER BY seq DESC LIMIT 1",
              [.text(grant.account.uuidString),.text(anchor)], map: { string($0,0) }).first,
            latest == expected.eventRef,
            try projectDotEvent(grant, anchor: anchor, event: latest, revision: revision) == expected
      else { throw DotError.unavailable }
      try db.run("INSERT INTO documents(bucket,key,value) VALUES(?,?,?)",
                 [.text(change.bucket),.text(change.key),.bytes(data)])
    }
  }

  private struct Assessment: Decodable {
    struct Result: Decodable {
      let source, importance, risk: String
      let actionNeeded: Bool
      let processingComplete, retryWhenAvailable: Bool?
      let reviewReasons: [String]
    }
    struct Correction: Decodable {}
    let result: Result
    let correction: Correction?
  }

  private struct ReplyHeaders: Decodable {
    let references: [String]?
  }

  private func projectDotEvent(_ grant: DotGrant, anchor: String, event: String, revision: String) throws -> DotEvent {
    let id = Cell.text(grant.account.uuidString)
    let evidence = try db.query("""
      SELECT t.logical,t.note,t.note_revision,d.revision,d.pending,t.invalidated,
             g.inbox=m.folder AND g.validity=m.validity AND s.logical=t.logical AND s.held=0 AND s.sent=0,
             t.native,t.arrived
        FROM dot_turns t JOIN dot_grants g ON g.account=t.account
        LEFT JOIN messages m ON m.id=t.anchor AND m.account=t.account
        LEFT JOIN summary_sources s ON s.id=t.anchor
        LEFT JOIN mail_summaries d ON d.kind=0 AND d.account=t.account AND d.scope=t.logical AND d.held=0
        WHERE t.account=? AND t.anchor=? AND t.arrived>=unixepoch()-2592000
      """, [id,.text(anchor)]) {
        (string($0,0),bytes($0,1),string($0,2),string($0,3),sqlite3_column_int($0,4),
         sqlite3_column_int($0,5),sqlite3_column_int($0,6),sqlite3_column_int($0,7),sqlite3_column_int64($0,8))
      }.first
    let row = try message(anchor)
    func status(_ state: String) -> DotEvent {
      DotEvent(eventRef: event, arrivalRef: grant.reference("arrival", evidence?.0 ?? anchor),
               threadRef: grant.reference("thread", row?.thread ?? anchor), state: state)
    }
    guard let row, let evidence, evidence.6 == 1, row.location.account == grant.account,
          !row.historical, !row.archiveExcluded, !row.isConversationDraft, !row.isConversationSent,
          !row.isAnnoyanceHeld else { return status("withdrawn") }
    guard row.complete, !row.analysisPending, !row.analysisRequested, let analysis = row.analysis else {
      return status("pending")
    }
    guard evidence.5 == 0, !row.needsRiskBackfill, row.analysisRevision == revision else { return status("stale") }
    guard let stored = try? JSONDecoder().decode(Assessment.self, from: analysis), stored.correction == nil,
          !row.review, row.riskBand == .safe, stored.result.risk == "ordinary",
          stored.result.processingComplete == true, stored.result.retryWhenAvailable != true,
          stored.result.reviewReasons.isEmpty, ["low","normal","high"].contains(stored.result.importance)
    else { return status("review") }
    guard stored.result.source == "local" else { return status("unavailable") }
    guard evidence.4 == 0 else { return status("pending") }
    guard evidence.2 == evidence.3, let note = try? JSONDecoder().decode(LocalMailNote.self, from: evidence.1)
    else { return status("unavailable") }
    guard note.revision == revision else { return status("stale") }
    guard note.topic != .withheld else { return status("review") }

    var result = status("current")
    result.reservedForNative = evidence.7 != 0
    result.arrivalTime = evidence.8
    result.priority = stored.result.importance
    let members = try conversationMembers(row)
    let later = members.filter { $0.id != anchor && $0.timestamp >= row.timestamp }
    let confirmed = later.contains { sent in
      guard sent.isConversationSent, sent.timestamp > row.timestamp, let wire = row.wireID else { return false }
      let header = try? JSONDecoder().decode(ReplyHeaders.self, from: sent.header)
      return (sent.localReplyParentID ?? header?.references?.last).flatMap(Self.normalizedID) == wire
    }
    if confirmed {
      result.action = "answered"
      result.reply = "confirmed"
      return result
    }
    // A newer branch or an unverified parent cannot prove the request is still open.
    result.reply = later.isEmpty && row.wireID != nil ? "none_seen" : "unknown"
    let open = stored.result.actionNeeded && row.attention
    result.action = open ? (result.reply == "unknown" ? "unknown" : "open") : "none"
    switch note.topic {
    case .interview, .invitation:
      result.label = "Interview"
      result.summary = open ? "The sender requests an interview response." : "The sender shared an interview update."
    case .acknowledgment where !open:
      result.label = "Acknowledgment"
      result.summary = "The sender acknowledged receipt."
    case .reply where open:
      result.summary = "The sender requests a reply."
    default:
      result.summary = open ? "The sender asks for action." : "The sender shared an update."
    }
    if result.action == "open" {
      result.nextStep = note.topic == .invitation ? "confirm_attendance" : note.topic == .reply ? "reply" : "review_request"
      result.deadline = note.deadline
    }
    return result
  }
}
