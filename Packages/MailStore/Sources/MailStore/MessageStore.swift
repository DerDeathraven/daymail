import Foundation
import SQLite3

public struct MailLocation: Codable, Hashable, Sendable {
  public var account: UUID
  public var folder: String
  public var validity: UInt32
  public var uid: UInt32
  public init(_ account: UUID, _ folder: String, _ validity: UInt32, _ uid: UInt32) {
    self.account = account
    self.folder = folder
    self.validity = validity
    self.uid = uid
  }
  var bindings: [Cell] {
    [.text(account.uuidString), .text(folder), .number(Int64(validity)), .number(Int64(uid))]
  }
}

public enum MailFilter: Sendable {
  case all, inbox, annoyance
  case account(UUID)
  case accountInbox(UUID)
  case unreadInbox(account: UUID?, day: DateInterval)
  case attention, review
  case folder(UUID, String)
  case flagged
  case risk(RiskBand)
  case tag(SmartTag)
}

public enum SmartTag: String, Codable, CaseIterable, Hashable, Sendable {
  case newsletter, important, shopping, delivery

  // Persisted bit assignments are independent of declaration and display order.
  var bit: Int64 {
    switch self {
    case .newsletter: 1
    case .important: 2
    case .shopping: 4
    case .delivery: 8
    }
  }

  var predicate: String { "(smart_tags & \(bit)) != 0" }
  static func mask(_ tags: [Self], for analysis: Data?) -> Int64 {
    // Review can withhold autofiling for otherwise ordinary mail. Validate the stored verdict
    // independently of the optional green band before publishing the caller's selected tags.
    guard !tags.isEmpty, let analysis,
          let result = try? JSONDecoder().decode(TagAssessment.self, from: analysis).result,
          result.risk == "ordinary", result.processingComplete == true,
          ["local", "cloud", "codex"].contains(result.source), result.retryWhenAvailable != true else { return 0 }
    return tags.reduce(0) { $0 | $1.bit }
  }
}

private struct TagAssessment: Decodable {
  struct Result: Decodable {
    let risk, source: String
    let processingComplete, retryWhenAvailable: Bool?
  }
  let result: Result
}

/// An absent band means the message has no assessed safety classification.
public enum RiskBand: String, Codable, Hashable, Sendable {
  case safe, suspicious, scam
}

public enum MailListOrder: String, CaseIterable, Hashable, Sendable {
  case newest, oldest, importantFirst
}

/// Provider search results from one mailbox generation. The caller supplies its account and folder.
public struct MailUIDMatch: Sendable, Encodable {
  public let validity: UInt32
  public let uids: [UInt32]
  public init(validity: UInt32, uids: [UInt32]) {
    self.validity = validity
    self.uids = uids
  }
  fileprivate func uidList() throws -> Cell {
    .text(String(decoding: try JSONEncoder().encode(uids), as: UTF8.self))
  }
}

public struct IndexedMessage: Sendable {
  public var id: String
  public var location: MailLocation
  public var timestamp: Int64
  public var sender: String
  public var subject: String
  public var snippet: String
  public var thread: String
  public internal(set) var conversationCount = 1
  public var isConversationSent = false
  public var isConversationDraft = false
  /// A provider draft flag can apply outside the account's designated Drafts folder.
  public var conversationDraftFlag: Bool?
  /// Parent wire ID for a confirmed local send whose Sent copy omits the original reply header.
  public var localReplyParentID: String?
  var wireID: String?
  var conversationPriority: Bool?
  public var read: Bool
  public var flagged: Bool
  public var historical: Bool
  /// Insertion hint supplied only by the inbox inventory pass, never by cache hydration.
  public var freshInboxInventory = false
  public var attention: Bool
  public var review: Bool
  public var complete: Bool
  public var header: Data
  public var analysis: Data?
  public var riskBand: RiskBand?
  public internal(set) var needsRiskBackfill = false
  public internal(set) var analysisPending = false
  public internal(set) var analysisRequested = false
  public internal(set) var analysisRevision: String?
  public internal(set) var needsTagBackfill = false
  public internal(set) var storedSmartTags: [SmartTag] = []
  public internal(set) var annoyanceDisposition: AnnoyanceDisposition = .none
  public var isAnnoyanceHeld: Bool { annoyanceDisposition == .held }
  public var isAnnoyanceListed: Bool { annoyanceDisposition != .none }
  public var smartTags: [SmartTag] {
    switch annoyanceDisposition {
    case .held: []
    case .important: SmartTag.allCases.filter { $0 == .important || storedSmartTags.contains($0) }
    case .none: storedSmartTags
    }
  }
  public var archiveExcluded = false
  public var isPriorityForList: Bool {
    conversationPriority ?? (!isAnnoyanceHeld && (attention || annoyanceDisposition == .important) && !review
      && riskBand == .safe && !needsRiskBackfill && complete && analysis != nil && !analysisPending)
  }
  fileprivate var assessmentSnapshot: [Cell] {
    [.text(id)] + location.bindings + [
      analysis.map(Cell.bytes) ?? .null, .number(analysisPending ? 1 : 0),
      analysisRevision.map(Cell.text) ?? .null, riskBand.map { .text($0.rawValue) } ?? .null,
      .number(archiveExcluded ? 1 : 0), .number(analysisRequested ? 1 : 0),
    ]
  }
  public init(
    id: String = UUID().uuidString, location: MailLocation, timestamp: Int64, sender: String,
    subject: String,
    snippet: String, thread: String? = nil, read: Bool, flagged: Bool, historical: Bool, complete: Bool,
    header: Data
  ) {
    self.id = id
    self.location = location
    self.timestamp = timestamp
    self.sender = sender
    self.subject = subject
    self.snippet = snippet
    self.thread = thread ?? "local:" + id
    self.read = read
    self.flagged = flagged
    self.historical = historical
    self.complete = complete
    self.header = header
    self.attention = true
    self.review = false
  }
}

/// A small atomic change to the journal. Used where a send transfers ownership
/// from the draft editor to the durable outbox.
public struct JournalChange: Sendable {
  let bucket: String
  let key: String
  let data: Data?
  public init<T: Encodable & Sendable>(put value: T, bucket: String, key: String) throws {
    self.bucket = bucket
    self.key = key
    self.data = try JSONEncoder().encode(value)
  }
  public init(removing bucket: String, key: String) {
    self.bucket = bucket
    self.key = key
    self.data = nil
  }
}

public actor MessageStore: MailRepository {
  let db: Database
  private static let riskPolicyVersion: Int64 = 4
  private static let archiveWork = """
    archive_excluded=0 AND requested=0 AND ((historical=1 AND (complete=0 OR pending=1))
      OR (complete=1 AND pending=0 AND (analysis IS NULL OR tags_current=0)))
    """
  private static let revisionWork = "archive_excluded=0 AND complete=1 AND pending=0 AND analysis IS NOT NULL"
  // The earlier newsletter rule missed some completed publication assessments. Older caches may
  // contain unreadable or partial assessment blobs. Keep the JSON lookups inside the valid branch.
  private static let cachedNewsletter = """
    archive_excluded=0 AND requested=0 AND pending=0 AND complete=1 AND analysis IS NOT NULL
      AND (risk_band IS NULL OR risk_band='safe')
      AND CASE WHEN json_valid(CAST(analysis AS TEXT)) THEN
        json_extract(CAST(analysis AS TEXT),'$.result.category')='Newsletters'
        AND json_extract(CAST(analysis AS TEXT),'$.result.risk')='ordinary'
        AND json_extract(CAST(analysis AS TEXT),'$.result.source') IN ('local','cloud','codex')
        AND json_extract(CAST(analysis AS TEXT),'$.result.processingComplete')=1
        AND json_extract(CAST(analysis AS TEXT),'$.result.retryWhenAvailable') IS NOT 1
        AND json_extract(CAST(analysis AS TEXT),'$.correction.review') IS NOT 1
      ELSE 0 END
    """

  public init(file: URL) throws {
    let database = try Database(file)
    try database.execute("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")
    try database.transaction {
      let version = try database.query("PRAGMA user_version", []) { sqlite3_column_int($0, 0) }.first ?? 0
      guard version <= 12 else { throw StoreError("This mail cache requires a newer version of Daymail.") }
      if version == 0 { try database.execute(Self.versionOneSchema) }
      if version < 2 {
        try database.execute(Self.versionTwoMigration)
      }
      if version < 3 {
        try database.execute("""
          ALTER TABLE messages ADD COLUMN smart_tags INTEGER NOT NULL DEFAULT 0;
          ALTER TABLE messages ADD COLUMN tags_current INTEGER NOT NULL DEFAULT 0;
          ALTER TABLE messages ADD COLUMN archive_excluded INTEGER NOT NULL DEFAULT 0;
          ALTER TABLE messages ADD COLUMN archive_after INTEGER NOT NULL DEFAULT 0;
          ALTER TABLE messages ADD COLUMN analysis_revision TEXT;
          ALTER TABLE messages ADD COLUMN requested INTEGER NOT NULL DEFAULT 0;
          UPDATE messages SET requested=1 WHERE pending=1 AND complete=1 AND analysis IS NOT NULL;
          CREATE INDEX requestedWork ON messages(archive_after,stamp DESC,id) WHERE requested=1 AND pending=1;
          CREATE INDEX archiveWork ON messages(archive_after,stamp DESC,id) WHERE \(Self.archiveWork);
          CREATE INDEX archiveCachedWork ON messages(archive_after,stamp DESC,id) WHERE \(Self.archiveWork) AND complete=1;
          CREATE INDEX archiveRevision ON messages(analysis_revision,archive_after,stamp DESC,id) WHERE \(Self.revisionWork);
          CREATE INDEX archiveFolderRole ON messages(account,folder,archive_excluded);
          PRAGMA user_version=3;
          """)
        for tag in SmartTag.allCases {
          try database.execute("CREATE INDEX byTag_\(tag.rawValue) ON messages(stamp DESC,id) WHERE \(tag.predicate)")
        }
      }
      if version < 4 {
        try database.execute("""
          UPDATE messages SET tags_current=0 WHERE tags_current=1 AND NOT (\(SmartTag.newsletter.predicate))
            AND \(Self.cachedNewsletter) AND EXISTS (SELECT 1 FROM bodies WHERE bodies.id=messages.id);
          PRAGMA user_version=4;
          """)
      }
      if version < 5 {
        // Auxiliary tables leave existing messages, locations, and model assessments intact.
        try database.execute("""
          CREATE TABLE IF NOT EXISTS annoyance_rules(
            value TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL CHECK(kind IN ('sender','domain')));
          CREATE TABLE IF NOT EXISTS annoyance_matches(
            message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
            rule TEXT NOT NULL REFERENCES annoyance_rules(value) ON DELETE CASCADE,
            PRIMARY KEY(message_id,rule)) WITHOUT ROWID;
          CREATE INDEX IF NOT EXISTS annoyanceByRule ON annoyance_matches(rule);
          PRAGMA user_version=5;
          """)
      }
      if version < 6 { try Self.migrateConversations(database) }
      if version < 7 {
        // SQLite's forced partial index must use the same provider predicate as the backfill query.
        try database.execute("""
          DROP INDEX IF EXISTS cachedNewsletterTags;
          CREATE INDEX cachedNewsletterTags ON messages(stamp DESC,id)
            WHERE tags_current=0 AND \(Self.cachedNewsletter);
          PRAGMA user_version=7;
          """)
      }
      if version < 8 { try Self.migrateProfiles(database) }
      if version < 9 { try Self.migrateMailSummaries(database) }
      if version < 11 { try Self.migrateSummaryPriority(database) }
      if version < 12 { try Self.migrateDotFeed(database) }
      try database.execute("""
        CREATE TABLE IF NOT EXISTS arrival_alerts(
          id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
          verdict INTEGER NOT NULL DEFAULT 0 CHECK(verdict IN (0,1,2)));
        CREATE INDEX IF NOT EXISTS bodyDownloads ON messages(account,folder,historical,stamp DESC,uid DESC)
        WHERE complete=0;
        CREATE INDEX IF NOT EXISTS accountArchiveRevision
          ON messages(account,analysis_revision,archive_after,stamp DESC,id) WHERE \(Self.revisionWork);
        """)
    }
    try Self.resumeConversationMigration(database)
    db = database
  }

  static let versionTwoMigration = """
    ALTER TABLE messages ADD COLUMN risk_band TEXT CHECK(risk_band IN ('safe','suspicious','scam'));
    ALTER TABLE messages ADD COLUMN risk_policy_version INTEGER NOT NULL DEFAULT 0;
    CREATE INDEX byRiskBand ON messages(risk_band,stamp DESC,id) WHERE risk_band IS NOT NULL;
    CREATE INDEX riskBackfill ON messages(risk_policy_version,stamp DESC,id)
      WHERE analysis IS NOT NULL OR complete=1;
    PRAGMA user_version=2;
    """

  static let versionOneSchema = """
      CREATE TABLE IF NOT EXISTS messages(
        id TEXT PRIMARY KEY, account TEXT NOT NULL, folder TEXT NOT NULL, validity INTEGER NOT NULL, uid INTEGER NOT NULL,
        stamp INTEGER NOT NULL, sender TEXT NOT NULL, subject TEXT NOT NULL, snippet TEXT NOT NULL, thread TEXT NOT NULL,
        seen INTEGER NOT NULL, flagged INTEGER NOT NULL, historical INTEGER NOT NULL, complete INTEGER NOT NULL,
        header BLOB NOT NULL, analysis BLOB, attention INTEGER NOT NULL, review INTEGER NOT NULL, pending INTEGER NOT NULL,
        UNIQUE(account,folder,validity,uid));
      CREATE INDEX IF NOT EXISTS chronological ON messages(stamp DESC, id);
      CREATE INDEX IF NOT EXISTS byThread ON messages(account,thread,stamp);
      CREATE INDEX IF NOT EXISTS pendingAnalysis ON messages(pending,historical,stamp DESC);
      CREATE TABLE IF NOT EXISTS bodies(id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,payload BLOB NOT NULL);
      CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(id UNINDEXED, sender, subject, body, tokenize='unicode61');
      CREATE TRIGGER IF NOT EXISTS removeSearch AFTER DELETE ON messages BEGIN DELETE FROM search WHERE rowid=old.rowid; END;
      CREATE TABLE IF NOT EXISTS documents(bucket TEXT, key TEXT, value BLOB NOT NULL, PRIMARY KEY(bucket,key));
      """

  public func commit(_ changes: [JournalChange]) throws {
    try db.transaction {
      for change in changes { try applyJournalChange(change) }
    }
  }
  func applyJournalChange(_ change: JournalChange) throws {
    if let data = change.data {
      try db.run("INSERT OR REPLACE INTO documents VALUES(?,?,?)",
                 [.text(change.bucket), .text(change.key), .bytes(data)])
    } else {
      try db.run("DELETE FROM documents WHERE bucket=? AND key=?", [.text(change.bucket), .text(change.key)])
    }
  }
  public func put<T: Encodable & Sendable>(_ value: T, bucket: String, key: String) throws {
    try db.run(
      "INSERT OR REPLACE INTO documents VALUES (?,?,?)",
      [.text(bucket), .text(key), .bytes(try JSONEncoder().encode(value))])
  }
  public func value<T: Decodable & Sendable>(_ type: T.Type, bucket: String, key: String) throws
    -> T?
  {
    try db.query(
      "SELECT value FROM documents WHERE bucket=? AND key=?", [.text(bucket), .text(key)]
    ) { try JSONDecoder().decode(T.self, from: bytes($0, 0)) }.first
  }
  public func values<T: Decodable & Sendable>(_ type: T.Type, bucket: String) throws -> [T] {
    try db.query("SELECT value FROM documents WHERE bucket=? ORDER BY key", [.text(bucket)]) {
      try JSONDecoder().decode(T.self, from: bytes($0, 0))
    }
  }
  public func remove(bucket: String, key: String) throws {
    try db.run("DELETE FROM documents WHERE bucket=? AND key=?", [.text(bucket), .text(key)])
  }

  // A body or duplicate header can predate a read action. Existing rows get
  // flags through updateFlags and keep their identity, corrections and backfill status.
  @discardableResult public func upsert(_ record: IndexedMessage, body: Data?, text: String, enqueueAlert: Bool = false) throws
    -> String
  {
    try db.transaction {
      let old = try byLocation(record.location)
      let id = old?.id ?? record.id
      let flags: [Cell] = [.number(record.read ? 1 : 0), .number(record.flagged ? 1 : 0)]
      var header = record.header
      if let old {
        header = body == nil
          ? Self.mergingThreadHeaders(old.header, with: record.header)
          : Self.mergingThreadHeaders(record.header, with: old.header)
        if body == nil && header != old.header {
          try db.run("UPDATE messages SET header=? WHERE id=?", [.bytes(header), .text(id)])
        }
      } else {
        try db.run(
          """
          INSERT INTO messages(id,account,folder,validity,uid,stamp,sender,subject,snippet,thread,seen,flagged,historical,complete,header,attention,review,pending,archive_excluded)
          VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
          """,
          [.text(id)] + record.location.bindings + [
            .number(record.timestamp), .text(record.sender), .text(record.subject),
            .text(record.snippet), .text("local:" + id),
          ] + flags + [
            .number(record.historical ? 1 : 0), .number(record.complete ? 1 : 0),
            .bytes(record.header), .number(1), .number(0), .number(0), .number(record.archiveExcluded ? 1 : 0),
          ])
        try indexAnnoyanceRules(id: id, sender: record.sender)
        if enqueueAlert && !record.historical {
          try db.run("INSERT INTO arrival_alerts(id) VALUES(?)", [.text(id)])
        }
      }
      let sent = record.isConversationSent || old?.isConversationSent == true
      let flag = record.conversationDraftFlag ?? old?.conversationDraftFlag ?? false
      if flag != (old?.conversationDraftFlag ?? false) {
        try db.run("UPDATE messages SET conversation_draft_flag=? WHERE id=?", [.number(flag ? 1 : 0), .text(id)])
      }
      try Self.indexConversation(db, id: id, account: record.location.account.uuidString, header: header,
                                 sent: sent, draft: record.isConversationDraft || flag,
                                 parent: record.localReplyParentID ?? old?.localReplyParentID)
      if old == nil && record.freshInboxInventory && !record.historical {
        try enrollDotArrival(id, reservedForNative: enqueueAlert)
      }
      if old?.complete == true && body == nil { return id }
      let rowid = try db.query("SELECT rowid FROM messages WHERE id=?", [.text(id)]) {
        sqlite3_column_int64($0, 0)
      }[0]
      try db.run(
        "INSERT OR REPLACE INTO search(rowid,id,sender,subject,body) VALUES(?,?,?,?,?)",
        [.number(rowid), .text(id), .text(record.sender), .text(record.subject), .text(text)])
      if let body {
        try db.run("""
          INSERT INTO bodies VALUES(?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload
          WHERE bodies.payload IS NOT excluded.payload
          """, [.text(id), .bytes(body)])
        try db.run(
          """
          UPDATE messages SET complete=1,snippet=?,header=?,pending=(pending=1 OR analysis IS NULL),
            risk_policy_version=CASE WHEN complete=0 THEN 0 ELSE risk_policy_version END,
            risk_band=CASE WHEN complete=0 AND risk_band='safe' THEN NULL ELSE risk_band END,
            tags_current=CASE WHEN complete=0 THEN 0 ELSE tags_current END,
            archive_after=CASE WHEN complete=0 THEN 0 ELSE archive_after END
          WHERE id=?
          """,
          [.text(record.snippet), .bytes(header), .text(id)])
      }
      return id
    }
  }

  public func pendingArrivalAlerts() throws -> [String] {
    try db.query("SELECT id FROM arrival_alerts ORDER BY rowid", []) { string($0, 0) }
  }
  public func arrivalAlertsForDelivery(importantOnly: Bool) throws -> [String] {
    if importantOnly {
      return try db.query("SELECT id FROM arrival_alerts WHERE verdict<>0 ORDER BY rowid", []) { string($0, 0) }
    }
    return try db.query("""
      SELECT arrival_alerts.id FROM arrival_alerts JOIN messages ON messages.id=arrival_alerts.id
      WHERE verdict<>0 OR (\(Self.annoyanceDispositionSQL))<>1 ORDER BY arrival_alerts.rowid
      """, []) { string($0, 0) }
  }
  public func arrivalAlertVerdict(_ id: String) throws -> ArrivalAlertVerdict? {
    let value = try db.query("SELECT verdict FROM arrival_alerts WHERE id=?", [.text(id)]) { Int(sqlite3_column_int($0, 0)) }.first
    return value.flatMap(ArrivalAlertVerdict.init(rawValue:))
  }
  public func nextArrivalAlertAssessments(account: UUID?, heldOnly: Bool, limit: Int) throws -> [IndexedMessage] {
    var clause = "id IN (SELECT id FROM arrival_alerts WHERE verdict=0) AND archive_after<=unixepoch() AND requested=0"
    if account != nil { clause += " AND account=?" }
    if heldOnly { clause += " AND (" + Self.annoyanceDispositionSQL + ")=1" }
    return try select(clause, account.map { [.text($0.uuidString)] } ?? [], limit: limit)
  }
  public func removeArrivalAlert(_ id: String) throws {
    try db.run("DELETE FROM arrival_alerts WHERE id=?", [.text(id)])
  }
  public func discardArrivalAlerts() throws {
    try db.run("DELETE FROM arrival_alerts", [])
  }

  public func body(_ id: String) throws -> Data? {
    try db.query("SELECT payload FROM bodies WHERE id=?", [.text(id)]) { bytes($0, 0) }.first
  }
  public func message(_ id: String) throws -> IndexedMessage? {
    try select("id=?", [.text(id)], limit: 1).first
  }
  public func byLocation(_ l: MailLocation) throws -> IndexedMessage? {
    try select("account=? AND folder=? AND validity=? AND uid=?", l.bindings, limit: 1).first
  }
  public func forgetMessage(_ id: String, at location: MailLocation) throws {
    try db.run("DELETE FROM messages WHERE id=? AND account=? AND folder=? AND validity=? AND uid=?",
               [.text(id)] + location.bindings)
  }
  public func updateFlags(_ id: String, read: Bool?, flagged: Bool?) throws {
    try db.run(
      "UPDATE messages SET seen=coalesce(?,seen), flagged=coalesce(?,flagged) WHERE id=?",
      [
        read.map { .number($0 ? 1 : 0) } ?? .null, flagged.map { .number($0 ? 1 : 0) } ?? .null,
        .text(id),
      ])
  }
  public func relocate(_ id: String, from: MailLocation, to: MailLocation, archiveExcluded: Bool) throws {
    try db.transaction {
      try db.run(
        """
        UPDATE messages SET account=?,folder=?,validity=?,uid=?,archive_excluded=?5,
          smart_tags=CASE WHEN ?5 THEN 0 ELSE smart_tags END,
          tags_current=CASE WHEN archive_excluded!=?5 THEN 0 ELSE tags_current END,
          archive_after=CASE WHEN requested=1 THEN archive_after ELSE 0 END
        WHERE id=? AND account=? AND folder=? AND validity=? AND uid=?
        """,
        to.bindings + [.number(archiveExcluded ? 1 : 0), .text(id)] + from.bindings)
      guard sqlite3_changes(db.handle) == 1 else {
        throw StoreError("This message changed location. Refresh the mailbox.")
      }
      try removeArrivalAlert(id)
      try updateMovedConversation(id, from: from, to: to)
    }
  }
  public func setArchiveExcluded(_ excluded: Bool, account: UUID, folder: String) throws {
    try db.run("""
      UPDATE messages SET archive_excluded=?1,smart_tags=0,tags_current=0,
        archive_after=CASE WHEN requested=1 THEN archive_after ELSE 0 END
      WHERE account=?2 AND folder=?3 AND archive_excluded=?4
      """, [.number(excluded ? 1 : 0), .text(account.uuidString), .text(folder), .number(excluded ? 0 : 1)])
  }
  public func reconcile(account: UUID, folder: String, validity: UInt32, uids: Set<UInt32>) throws
    -> Set<UInt32>
  {
    let scope: [Cell] = [.text(account.uuidString), .text(folder)]
    return try db.transaction {
      try db.run(
        "DELETE FROM messages WHERE account=? AND folder=? AND validity<>?",
        scope + [.number(Int64(validity))])
      let known = Set(
        try db.query("SELECT uid FROM messages WHERE account=? AND folder=?", scope) {
          UInt32(sqlite3_column_int64($0, 0))
        })
      for uid in known.subtracting(uids) {
        try db.run(
          "DELETE FROM messages WHERE account=? AND folder=? AND uid=?",
          scope + [.number(Int64(uid))])
      }
      return known.intersection(uids)
    }
  }
  public func missingBodies(account: UUID, folder: String, since: Int64, historical: Bool?, limit: Int) throws -> [UInt32] {
    var filters = "account=? AND folder=? AND complete=0 AND stamp>=? AND archive_after<=?"
    var values: [Cell] = [.text(account.uuidString), .text(folder), .number(since),
                          .number(Int64(Date().timeIntervalSince1970))]
    if let historical {
      filters += " AND historical=?"
      values.append(.number(historical ? 1 : 0))
    }
    values.append(.number(Int64(max(0, limit))))
    return try db.query(
      "SELECT uid FROM messages WHERE \(filters) ORDER BY stamp DESC,uid DESC LIMIT ?", values
    ) { UInt32(sqlite3_column_int64($0, 0)) }
  }
  public func removeFolder(account: UUID, folder: String) throws {
    let scope: [Cell] = [.text(account.uuidString), .text(folder)]
    try db.transaction {
      try db.run("DELETE FROM messages WHERE account=? AND folder=?", scope)
      try db.run("DELETE FROM conversation_folder_roles WHERE account=? AND folder=?", scope)
    }
  }
  public func forgetAccount(_ id: UUID) throws {
    try db.transaction {
      try db.run("DELETE FROM dot_grants WHERE account=?", [.text(id.uuidString)])
      try db.run("DELETE FROM messages WHERE account=?", [.text(id.uuidString)])
      try db.run("DELETE FROM profile_statistics WHERE account=?", [.text(id.uuidString)])
      try db.run("DELETE FROM conversation_tokens WHERE account=?", [.text(id.uuidString)])
      try db.run("DELETE FROM conversation_folder_roles WHERE account=?", [.text(id.uuidString)])
    }
  }
  public func analyze(_ id: String, result: Data, attention: Bool, review: Bool, riskBand: RiskBand?,
                      smartTags: [SmartTag], revision: String?) throws {
    try db.run(
      Self.updateAnalysis + " WHERE id=?",
      assessmentValues(result: result, attention: attention, review: review, riskBand: riskBand)
        + [.number(SmartTag.mask(smartTags, for: result)), revision.map(Cell.text) ?? .null, .text(id)])
  }

  private static let updateAnalysis = """
    UPDATE messages SET analysis=?1,attention=?2,review=?3,risk_band=?4,risk_policy_version=?5,pending=0,requested=0,
      smart_tags=CASE WHEN (?4 IS NULL OR ?4='safe') AND complete=1 AND archive_excluded=0 THEN ?6 ELSE 0 END,
      tags_current=complete,analysis_revision=COALESCE(?7,analysis_revision),archive_after=0
    """

  private static let matchesSnapshot = """
     WHERE id=? AND account=? AND folder=? AND validity=? AND uid=? AND analysis IS ?
       AND pending=? AND analysis_revision IS ? AND risk_band IS ? AND archive_excluded=? AND requested=?
    """

  public func finishAnalysis(_ row: IndexedMessage, result: Data, attention: Bool, review: Bool,
                             riskBand: RiskBand?, smartTags: [SmartTag], revision: String?, archive: Bool,
                             arrivalImportant: Bool? = nil) throws -> Bool {
    let eligibility = archive ? " AND archive_excluded=0 AND requested=0" : ""
    return try db.transaction {
      try db.run(Self.updateAnalysis + Self.matchesSnapshot + " AND complete=1" + eligibility,
        assessmentValues(result: result, attention: attention, review: review, riskBand: riskBand)
          + [.number(SmartTag.mask(smartTags, for: result)), revision.map(Cell.text) ?? .null] + row.assessmentSnapshot)
      guard sqlite3_changes(db.handle) == 1 else { return false }
      if let arrivalImportant {
        try db.run("UPDATE arrival_alerts SET verdict=? WHERE id=? AND verdict=0",
                   [.number(arrivalImportant ? 2 : 1), .text(row.id)])
      } else if archive || row.analysisRequested {
        try removeArrivalAlert(row.id)
      }
      try db.run("UPDATE dot_turns SET invalidated=0 WHERE anchor=? AND invalidated=1", [.text(row.id)])
      return true
    }
  }

  public func correctAssessment(_ row: IndexedMessage, result: Data, attention: Bool, review: Bool,
                                riskBand: RiskBand?, smartTags: [SmartTag]) throws -> Bool {
    let update = """
      UPDATE messages SET analysis=?1,attention=?2,review=?3,
        risk_band=CASE WHEN pending=1 OR complete=0 THEN NULLIF(?4,'safe') ELSE ?4 END,
        smart_tags=CASE WHEN (?4 IS NULL OR ?4='safe') AND complete=1 AND pending=0 AND archive_excluded=0
          THEN ?5 ELSE 0 END
      """
    return try db.transaction {
      try db.run(update + Self.matchesSnapshot,
        [.bytes(result), .number(attention ? 1 : 0), .number(review ? 1 : 0),
         riskBand.map { .text($0.rawValue) } ?? .null, .number(SmartTag.mask(smartTags, for: result))]
          + row.assessmentSnapshot)
      guard sqlite3_changes(db.handle) == 1 else { return false }
      try removeArrivalAlert(row.id)
      return true
    }
  }

  public func backfillTags(_ id: String, previousAnalysis: Data?, tags: [SmartTag]) throws {
    try db.run("""
      UPDATE messages SET smart_tags=CASE WHEN risk_band IS NULL OR risk_band='safe' THEN ? ELSE 0 END,tags_current=1
      WHERE id=? AND analysis IS ? AND analysis IS NOT NULL AND pending=0 AND complete=1
        AND archive_excluded=0 AND tags_current=0
      """, [.number(SmartTag.mask(tags, for: previousAnalysis)), .text(id), previousAnalysis.map(Cell.bytes) ?? .null])
  }

  public func cachedTagBackfillBatch(limit: Int) throws -> [IndexedMessage] {
    try select("""
      tags_current=0 AND \(Self.cachedNewsletter) AND risk_policy_version=?
        AND EXISTS (SELECT 1 FROM bodies WHERE bodies.id=messages.id)
      """, [.number(Self.riskPolicyVersion)], source: "messages INDEXED BY cachedNewsletterTags", limit: limit)
  }

  @discardableResult
  public func finishCachedTagBackfill(_ row: IndexedMessage, tags: [SmartTag]?) throws -> Bool {
    // A missing or unreadable cache entry retires the repair without changing any saved tags.
    // If a correction, move, retry or new assessment won the race, its state takes precedence.
    let mask = tags.map { Cell.number(SmartTag.mask($0, for: row.analysis)) } ?? .null
    try db.run("UPDATE messages SET smart_tags=coalesce(?,smart_tags),tags_current=1" + Self.matchesSnapshot
      + " AND tags_current=0 AND " + Self.cachedNewsletter + " AND risk_policy_version=?",
      [mask] + row.assessmentSnapshot + [.number(Self.riskPolicyVersion)])
    return sqlite3_changes(db.handle) == 1
  }

  public func deferArchive(_ id: String, until: Date) throws {
    try db.run("UPDATE messages SET archive_after=? WHERE id=?",
               [.number(Int64(ceil(until.timeIntervalSince1970))), .text(id)])
  }

  /// Keep both pending and explicit-request intent. A correction, move, or replacement that
  /// completed during inference invalidates the entire write, including the retry deadline.
  public func deferAnalysis(_ row: IndexedMessage, until: Date,
                            provisional: (result: Data, attention: Bool, review: Bool, riskBand: RiskBand?)?) throws -> Bool {
    let deadline = Cell.number(Int64(ceil(until.timeIntervalSince1970)))
    if let provisional {
      guard row.complete, row.analysisRevision == nil else { return false }
      let warningBands: [RiskBand] = [.scam, .suspicious]
      let band = warningBands.first { $0 == row.riskBand || $0 == provisional.riskBand }
      try db.run("""
        UPDATE messages SET archive_after=?,analysis=?,attention=?,review=?,risk_band=?,smart_tags=0,tags_current=0
        """ + Self.matchesSnapshot + """
         AND complete=1 AND (analysis IS NULL OR CASE WHEN json_valid(CAST(analysis AS TEXT))
           THEN json_extract(CAST(analysis AS TEXT),'$.result') IS NULL ELSE 0 END)
        """,
        [deadline, .bytes(provisional.result), .number(provisional.attention ? 1 : 0), .number(provisional.review ? 1 : 0),
         band.map { .text($0.rawValue) } ?? .null] + row.assessmentSnapshot)
    } else {
      try db.run("UPDATE messages SET archive_after=?" + Self.matchesSnapshot, [deadline] + row.assessmentSnapshot)
    }
    return sqlite3_changes(db.handle) == 1
  }

  public func archiveCandidates(limit: Int) throws -> [IndexedMessage] {
    try readyArchiveWork(limit: limit, cachedOnly: false)
  }

  private func readyArchiveWork(limit: Int, cachedOnly: Bool, account: UUID? = nil) throws -> [IndexedMessage] {
    let cacheFilter = cachedOnly ? " AND complete=1" : ""
    let index = cachedOnly ? "archiveCachedWork" : "archiveWork"
    return try select(Self.archiveWork + cacheFilter + " AND archive_after<=?" + (account == nil ? "" : " AND account=?"),
                      [.number(Int64(Date().timeIntervalSince1970))] + (account.map { [.text($0.uuidString)] } ?? []), source: "messages INDEXED BY " + index,
                      order: "archive_after,stamp DESC,id", limit: limit)
  }

  public func archiveCandidates(currentRevision: String, account: UUID?, limit: Int, cachedOnly: Bool) throws -> [IndexedMessage] {
    guard limit > 0 else { return [] }
    let rows = try readyArchiveWork(limit: limit, cachedOnly: cachedOnly, account: account)
    guard rows.count < limit else { return rows }
    // Revision is the leading index key. Three disjoint seeks keep an idle poll independent
    // of the size of the already-updated archive. Old null revisions mean never versioned.
    let now = Cell.number(Int64(Date().timeIntervalSince1970))
    var candidates = rows
    for (comparison, versions) in [("IS NULL", [Cell]()), ("<?", [.text(currentRevision)]),
                                   (">?", [.text(currentRevision)])] {
      let clause = Self.revisionWork + " AND analysis_revision " + comparison
        + " AND tags_current=1 AND archive_after<=?" + (account == nil ? "" : " AND account=?")
      let stale = try select(clause, versions + [now] + (account.map { [.text($0.uuidString)] } ?? []),
                             source: "messages INDEXED BY " + (account == nil ? "archiveRevision" : "accountArchiveRevision"),
                             order: "analysis_revision,archive_after,stamp DESC,id", limit: limit - candidates.count)
      candidates.append(contentsOf: stale)
      if candidates.count == limit { break }
    }
    return candidates
  }
  public func riskBackfillBatch(limit: Int) throws -> [IndexedMessage] {
    try select("(analysis IS NOT NULL OR complete=1) AND risk_policy_version<?",
               [.number(Self.riskPolicyVersion)], order: "risk_policy_version,stamp DESC,id", limit: limit)
  }
  public func backfillRisk(_ id: String, previousAnalysis: Data?, result: Data?, attention: Bool,
                           review: Bool, riskBand: RiskBand?) throws {
    // The local check can overlap manual correction, reanalysis or removal of the row.
    let tagsStillCurrent = "analysis IS ?1 AND (?4 IS risk_band OR (risk_band IS NULL AND ?4='safe'))"
    try db.run(
      """
      UPDATE messages SET analysis=?1,
        attention=CASE WHEN pending=1 AND ?4='safe' THEN attention ELSE ?2 END,
        review=CASE WHEN pending=1 AND ?4='safe' THEN review ELSE ?3 END,
        risk_band=CASE WHEN pending=1 THEN NULLIF(?4,'safe') ELSE ?4 END,risk_policy_version=?,
        smart_tags=CASE WHEN (?4 IS NULL OR ?4='safe') AND \(tagsStillCurrent)
          THEN smart_tags ELSE 0 END,
        tags_current=CASE WHEN \(tagsStillCurrent) THEN tags_current ELSE 0 END
      WHERE id=? AND analysis IS ? AND risk_policy_version<?
      """,
      assessmentValues(result: result, attention: attention, review: review, riskBand: riskBand)
        + [.text(id), previousAnalysis.map(Cell.bytes) ?? .null, .number(Self.riskPolicyVersion)])
  }
  private func assessmentValues(result: Data?, attention: Bool, review: Bool, riskBand: RiskBand?) -> [Cell] {
    [result.map(Cell.bytes) ?? .null, .number(attention ? 1 : 0), .number(review ? 1 : 0),
     riskBand.map { .text($0.rawValue) } ?? .null, .number(Self.riskPolicyVersion)]
  }
  public func queueAnalysis(_ id: String) throws {
    try db.transaction {
      try db.run(
        """
        UPDATE messages SET pending=complete,requested=complete,risk_band=CASE WHEN risk_band='safe' THEN NULL ELSE risk_band END,
          smart_tags=0,tags_current=0,archive_after=0 WHERE id=?
        """,
        [.text(id)])
      try removeArrivalAlert(id)
    }
  }
  public func nextAnalysis() throws -> IndexedMessage? {
    try select("pending=1 AND (archive_excluded=0 OR requested=1) AND archive_after<=?",
               [.number(Int64(Date().timeIntervalSince1970))],
               order: "requested DESC,historical ASC,stamp DESC,id", limit: 1).first
  }
  public func nextAnalysis(historical: Bool) throws -> IndexedMessage? {
    try select("pending=1 AND requested=0 AND historical=? AND archive_excluded=0 AND archive_after<=?",
               [.number(historical ? 1 : 0), .number(Int64(Date().timeIntervalSince1970))],
               order: "stamp DESC,id", limit: 1).first
  }
  public func nextRequestedAnalysis() throws -> IndexedMessage? {
    try select("requested=1 AND pending=1 AND archive_after<=?", [.number(Int64(Date().timeIntervalSince1970))],
               source: "messages INDEXED BY requestedWork", order: "archive_after,stamp DESC,id", limit: 1).first
  }
  // Classification is evaluated against the current saved assessment. A retry or correction takes
  // effect on the next query, without rewriting the analysis or its original Smart Tags.
  static let annoyanceDispositionSQL = """
    CASE WHEN lower(folder)!='inbox' OR archive_excluded=1 OR NOT EXISTS
      (SELECT 1 FROM annoyance_matches WHERE message_id=messages.id) THEN 0
    WHEN complete=1 AND pending=0 AND review=0 AND risk_band='safe' AND risk_policy_version>=\(riskPolicyVersion)
      AND (smart_tags & \(SmartTag.newsletter.bit))=0 AND CASE WHEN json_valid(CAST(analysis AS TEXT)) THEN
        json_extract(CAST(analysis AS TEXT),'$.result.risk')='ordinary'
        AND json_extract(CAST(analysis AS TEXT),'$.result.source') IN ('local','cloud','codex')
        AND json_extract(CAST(analysis AS TEXT),'$.result.processingComplete')=1
        AND json_extract(CAST(analysis AS TEXT),'$.result.retryWhenAvailable') IS NOT 1
        AND json_extract(CAST(analysis AS TEXT),'$.result.category') IN ('Action','Finance','Receipts','Personal','Work','Other')
        AND json_extract(CAST(analysis AS TEXT),'$.correction.review') IS NOT 1
        AND json_extract(CAST(analysis AS TEXT),'$.correction.attention') IS NOT 0
        AND (json_extract(CAST(analysis AS TEXT),'$.result.importance')='high' OR
          (json_extract(CAST(analysis AS TEXT),'$.result.importance')='normal' AND (
            json_extract(CAST(analysis AS TEXT),'$.result.actionNeeded')=1 OR
            json_extract(CAST(analysis AS TEXT),'$.result.category')='Receipts' OR
            (smart_tags & \(SmartTag.shopping.bit | SmartTag.delivery.bit))!=0)))
      ELSE 0 END THEN 2 ELSE 1 END
    """

  public func thread(_ message: IndexedMessage) throws -> [IndexedMessage] {
    Array(try conversationMembers(message).suffix(100).reversed())
  }
  public func page(filter: MailFilter, search: String = "", limit: Int = 100, offset: Int = 0,
                   risk: RiskBand? = nil, sort: MailListOrder = .newest, matching: MailUIDMatch? = nil)
    throws -> [IndexedMessage]
  {
    guard var query = try listCriteria(filter: filter, risk: risk) else { return [] }
    if let matching {
      guard case .folder = filter, !matching.uids.isEmpty else { return [] }
      query.clause += " AND validity=? AND uid IN (SELECT value FROM json_each(?))"
      query.bind += [.number(Int64(matching.validity)), try matching.uidList()]
    }
    let text = Self.searchCriteria(search)
    return try select(query.clause + " AND " + text.clause, query.bind + text.bind,
                      order: Self.listOrder(sort), limit: limit, offset: offset)
  }

  func listCriteria(filter: MailFilter, risk: RiskBand?) throws -> (clause: String, bind: [Cell], hasRules: Bool)? {
    var clause: String
    var bind: [Cell] = []
    var requiredRisk = risk
    let hasRules = try hasAnnoyanceRules()
    switch filter {
    case .annoyance:
      guard hasRules else { return nil }
      clause = "id IN (SELECT message_id FROM annoyance_matches) AND annoyance_disposition=1"
    case .all: clause = "1"
    case .inbox: clause = "lower(folder)='inbox'"
    case let .unreadInbox(account, day):
      clause = "lower(folder)='inbox' AND seen=0 AND stamp>=? AND stamp<?"
      bind = [.number(Int64(day.start.timeIntervalSince1970)), .number(Int64(day.end.timeIntervalSince1970))]
      if let account {
        clause += " AND account=?"
        bind.append(.text(account.uuidString))
      }
    case .account(let id):
      clause = "account=?"
      bind = [.text(id.uuidString)]
    case .accountInbox(let id):
      clause = "account=? AND lower(folder)='inbox'"
      bind = [.text(id.uuidString)]
    case .attention:
      clause = (hasRules ? "(attention=1 OR annoyance_disposition=2)" : "attention=1")
        + " AND (analysis IS NOT NULL OR lower(folder)='inbox')"
    case .review: clause = "review=1"
    case .flagged: clause = "flagged=1"
    case .risk(let band):
      guard risk == nil || risk == band else { return nil }
      requiredRisk = band
      clause = "1"
    case .tag(let tag):
      let tagPredicate = tag == .important && hasRules ? "(\(tag.predicate) OR annoyance_disposition=2)" : tag.predicate
      clause = tagPredicate + " AND risk_policy_version>=?"
      bind = [.number(Self.riskPolicyVersion)]
    case .folder(let account, let folder):
      clause = "account=? AND folder=?"
      bind = [.text(account.uuidString), .text(folder)]
    }
    if hasRules {
      switch filter {
      case .annoyance: break
      default: clause += " AND annoyance_disposition!=1"
      }
    }
    if let requiredRisk {
      clause += " AND risk_band=?"
      bind.append(.text(requiredRisk.rawValue))
      if requiredRisk == .safe {
        clause += " AND risk_policy_version>=?"
        bind.append(.number(Self.riskPolicyVersion))
      }
    }
    return (clause, bind, hasRules)
  }

  static func searchCriteria(_ search: String) -> (clause: String, bind: [Cell]) {
    var clause = "1"
    var bind = [Cell]()
    var words = [String]()
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = .current
    format.dateFormat = "yyyy-MM-dd"
    for component in search.split(whereSeparator: \.isWhitespace) {
      let term = String(component)
      if term.hasPrefix("from:"), term.count > 5 {
        clause += " AND instr(lower(sender),lower(?))>0"
        bind.append(.text(String(term.dropFirst(5))))
      } else if term.hasPrefix("after:"), let date = format.date(from: String(term.dropFirst(6))) {
        clause += " AND stamp>=?"
        bind.append(.number(Int64(date.timeIntervalSince1970)))
      } else if term.hasPrefix("before:"), let date = format.date(from: String(term.dropFirst(7))) {
        clause += " AND stamp<?"
        bind.append(.number(Int64(date.timeIntervalSince1970)))
      } else {
        words += term.split { !$0.isLetter && !$0.isNumber }.map(String.init)
      }
    }
    if !words.isEmpty {
      let expression = words.prefix(16).map { "\"" + $0 + "\"*" }.joined(separator: " AND ")
      clause += " AND rowid IN (SELECT rowid FROM search WHERE search MATCH ?)"
      bind.append(.text(expression))
    }
    return (clause, bind)
  }

  static func prioritySQL(assessed: String = "analysis IS NOT NULL") -> String {
    """
    CASE WHEN (attention=1 OR annoyance_disposition=2) AND annoyance_disposition!=1
      AND review=0 AND risk_band='safe' AND risk_policy_version>=\(riskPolicyVersion)
      AND complete=1 AND \(assessed) AND pending=0 THEN 1 ELSE 0 END
    """
  }

  static func listOrder(_ sort: MailListOrder) -> String {
    switch sort {
    case .newest: "stamp DESC,id"
    case .oldest: "stamp ASC,id"
    case .importantFirst: Self.prioritySQL() + " DESC,stamp DESC,id"
    }
  }

  public func uncachedSearchUIDs(account: UUID, folder: String, matching: MailUIDMatch, limit: Int)
    throws -> [UInt32]
  {
    guard !matching.uids.isEmpty, limit > 0 else { return [] }
    return try db.query("""
      SELECT hits.value FROM json_each(?) AS hits WHERE NOT EXISTS (
        SELECT 1 FROM messages WHERE account=? AND folder=? AND validity=? AND uid=hits.value
      ) GROUP BY hits.value ORDER BY MIN(hits.key) LIMIT ?
      """, [try matching.uidList(), .text(account.uuidString), .text(folder),
            .number(Int64(matching.validity)), .number(Int64(limit))]) {
        UInt32(sqlite3_column_int64($0, 0))
      }
  }
  func select(
    _ clause: String, _ bind: [Cell], source: String = "messages", order: String = "stamp DESC,id",
    limit: Int, offset: Int = 0
  ) throws -> [IndexedMessage] {
    try db.query(
      "SELECT \(Self.messageColumns) FROM \(source) WHERE \(clause) ORDER BY \(order) LIMIT ? OFFSET ?",
      bind + [.number(Int64(max(0, limit))), .number(Int64(max(0, offset)))], map: Self.decodeMessage)
  }

  static let messageColumns = """
    id,account,folder,validity,uid,stamp,sender,subject,snippet,thread,seen,flagged,historical,complete,header,attention,review,analysis,risk_band,risk_policy_version,
    pending,analysis_revision,tags_current,smart_tags,archive_excluded,requested,
    \(annoyanceDispositionSQL) AS annoyance_disposition,wire_id,\(sentEvidenceSQL),conversation_draft,
    conversation_draft_flag,conversation_local_parent
    """

  static func decodeMessage(_ row: OpaquePointer) throws -> IndexedMessage {
    guard let account = UUID(uuidString: string(row, 1)) else {
      throw StoreError("Invalid cached account ID.")
    }
    let loc = MailLocation(
      account, string(row, 2), UInt32(sqlite3_column_int64(row, 3)),
      UInt32(sqlite3_column_int64(row, 4)))
    var r = IndexedMessage(
      id: string(row, 0), location: loc, timestamp: sqlite3_column_int64(row, 5),
      sender: string(row, 6), subject: string(row, 7),
      snippet: string(row, 8), thread: string(row, 9), read: sqlite3_column_int(row, 10) != 0,
      flagged: sqlite3_column_int(row, 11) != 0,
      historical: sqlite3_column_int(row, 12) != 0, complete: sqlite3_column_int(row, 13) != 0,
      header: bytes(row, 14))
    r.attention = sqlite3_column_int(row, 15) != 0
    r.review = sqlite3_column_int(row, 16) != 0
    if sqlite3_column_type(row, 17) != SQLITE_NULL { r.analysis = bytes(row, 17) }
    r.riskBand = RiskBand(rawValue: string(row, 18))
    r.needsRiskBackfill = (r.complete || r.analysis != nil) && sqlite3_column_int64(row, 19) < Self.riskPolicyVersion
    r.analysisPending = sqlite3_column_int(row, 20) != 0
    if sqlite3_column_type(row, 21) != SQLITE_NULL { r.analysisRevision = string(row, 21) }
    r.archiveExcluded = sqlite3_column_int(row, 24) != 0
    r.analysisRequested = sqlite3_column_int(row, 25) != 0
    r.needsTagBackfill = r.complete && r.analysis != nil && !r.analysisPending && !r.archiveExcluded
      && sqlite3_column_int(row, 22) == 0
    let mask = sqlite3_column_int64(row, 23)
    r.annoyanceDisposition = AnnoyanceDisposition(rawValue: Int(sqlite3_column_int(row, 26))) ?? .none
    if sqlite3_column_type(row, 27) != SQLITE_NULL { r.wireID = string(row, 27) }
    r.isConversationSent = sqlite3_column_int(row, 28) != 0
    r.isConversationDraft = sqlite3_column_int(row, 29) != 0
    r.conversationDraftFlag = sqlite3_column_int(row, 30) != 0
    if sqlite3_column_type(row, 31) != SQLITE_NULL { r.localReplyParentID = string(row, 31) }
    if mask != 0 { r.storedSmartTags = SmartTag.allCases.filter { $0.bit & mask != 0 } }
    return r
  }
}
