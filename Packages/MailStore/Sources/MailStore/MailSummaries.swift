import Foundation
import SQLite3

public struct CachedMailSummaries: Sendable, Equatable {
  public let message, conversation, conversationThroughMessage: String?
  public let conversationPending: Bool
}

public struct MailSummaryQueueProgress: Sendable, Equatable {
  public let total, ready, promoted: Int
  /// Promoted jobs before this thread's first runnable promoted recap, in worker order.
  public let ahead: Int?
  /// The next retry deadline when all remaining recaps are deferred.
  public let retryAt: Date?

  public init(total: Int, ready: Int, promoted: Int, ahead: Int?, retryAt: Date?) {
    self.total = total
    self.ready = ready
    self.promoted = promoted
    self.ahead = ahead
    self.retryAt = retryAt
  }
}

public struct ReaderConversationSnapshot: Sendable {
  public let members: [(message: IndexedMessage, summaryKey: String?, summary: String?)]
  public let anchorSummary: CachedMailSummaries?
}

extension IndexedMessage {
  public var logicalSummaryKey: String { wireID.map { "wire:" + $0 } ?? "local:" + id }
}

private enum SummaryKind: Int64 { case message, conversation }

private struct SummaryKey: Sendable {
  let kind: SummaryKind
  let account: UUID
  let scope: String
  let held: Int64
  let revision: String
  let historical: Bool

  var scopeBindings: [Cell] { [.text(account.uuidString), .text(scope), .number(held)] }
  var jobBindings: [Cell] { [.number(kind.rawValue)] + scopeBindings + [.text(revision)] }
}

public struct MailMessageSummaryWork: Sendable {
  public let message: IndexedMessage
  fileprivate let key: SummaryKey
}

public struct MailConversationSummaryWork: Sendable {
  public let messages: [IndexedMessage]
  public let hasEarlierMessages: Bool
  public let singleMessageSummary: String?
  fileprivate let key: SummaryKey
  fileprivate let latestLogical: String
  fileprivate let latestStamp: Int64
}

public enum MailSummaryWork: Sendable {
  case message(MailMessageSummaryWork)
  case conversation(MailConversationSummaryWork)

  fileprivate var key: SummaryKey {
    switch self {
    case let .message(work): work.key
    case let .conversation(work): work.key
    }
  }
  public var account: UUID { key.account }
  public var historical: Bool { key.historical }
}

extension MessageStore {
  static func migrateSummaryPriority(_ db: Database) throws {
    let columns = try db.query("PRAGMA table_info(mail_summaries)", []) { string($0, 1) }
    if !columns.contains("priority") {
      try db.execute("ALTER TABLE mail_summaries ADD COLUMN priority INTEGER NOT NULL DEFAULT 0")
    }
    try installSummarySourceTriggers(db)
    try db.execute("""
      CREATE INDEX IF NOT EXISTS summaryPromotions ON mail_summaries(priority DESC,stamp DESC,account,scope,held)
        WHERE priority>0;
      PRAGMA user_version=11;
      """)
  }

  // Sources are physical folder copies. The two kinds of job use a logical message key
  // or a reply-header thread key, with the same account and held-mail boundary as the reader.
  static func migrateMailSummaries(_ db: Database) throws {
    try db.execute("""
      CREATE TABLE IF NOT EXISTS summary_sources(
        id TEXT PRIMARY KEY NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
        account TEXT NOT NULL, logical TEXT NOT NULL, thread TEXT NOT NULL, held INTEGER NOT NULL,
        historical INTEGER NOT NULL, stamp INTEGER NOT NULL, complete INTEGER NOT NULL, sent INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS summaryLogical ON summary_sources(account,logical,held,complete DESC,stamp,id);
      CREATE INDEX IF NOT EXISTS summaryMembers ON summary_sources(account,thread,held,logical,stamp);
      CREATE TABLE IF NOT EXISTS mail_summaries(
        kind INTEGER NOT NULL, account TEXT NOT NULL, scope TEXT NOT NULL, held INTEGER NOT NULL,
        historical INTEGER NOT NULL, stamp INTEGER NOT NULL, cached INTEGER NOT NULL,
        revision TEXT NOT NULL DEFAULT (hex(randomblob(16))), pending INTEGER NOT NULL DEFAULT 1,
        retry INTEGER NOT NULL DEFAULT 0, summary TEXT, latest TEXT, latest_stamp INTEGER,
        PRIMARY KEY(kind,account,scope,held)) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS summaryQueue ON mail_summaries(historical,stamp DESC,kind,account,scope,held)
        WHERE pending=1;
      CREATE INDEX IF NOT EXISTS summaryCachedQueue ON mail_summaries(historical,stamp DESC,kind,account,scope,held)
        WHERE pending=1 AND cached=1;
      CREATE INDEX IF NOT EXISTS summaryRetries ON mail_summaries(retry) WHERE pending=2;
      CREATE TABLE IF NOT EXISTS summary_backfill(cursor INTEGER NOT NULL,last INTEGER NOT NULL);
      INSERT INTO summary_backfill SELECT 0,MAX(rowid) FROM messages HAVING MAX(rowid)>0
        AND NOT EXISTS(SELECT 1 FROM summary_backfill);
      """)

    try db.execute("""
      CREATE TRIGGER IF NOT EXISTS queueSummaryOnInsert AFTER INSERT ON messages BEGIN
        \(summarySourceSQL(where: "id=new.id"))
      END;
      """)
    // Changes to the assessment can release a held message. Recompute the cheap projection
    // and wake work only if its source, direction or visibility actually changes.
    let fields = ["account","thread","wire_id","folder","archive_excluded","conversation_draft","conversation_sent",
                  "complete","stamp","pending","review","risk_band","risk_policy_version","smart_tags","analysis"]
    let changed = fields.map { "old.\($0) IS NOT new.\($0)" }.joined(separator: " OR ")
    try db.execute("""
      CREATE TRIGGER IF NOT EXISTS queueSummaryOnUpdate AFTER UPDATE OF \(fields.joined(separator: ",")) ON messages
      WHEN \(changed) BEGIN
        \(summarySourceSQL(where: "id=new.id"))
        DELETE FROM summary_sources WHERE id=new.id AND NOT EXISTS(SELECT 1 FROM messages WHERE id=new.id
          AND \(summaryEligible));
      END;
      CREATE TRIGGER IF NOT EXISTS summaryEnvelopeEdited AFTER UPDATE OF sender,subject ON messages
      WHEN old.sender IS NOT new.sender OR old.subject IS NOT new.subject BEGIN
        UPDATE summary_sources SET complete=complete WHERE id=new.id;
      END;
      CREATE TRIGGER IF NOT EXISTS summaryBodyEdited AFTER UPDATE OF payload ON bodies
      WHEN old.payload IS NOT new.payload BEGIN
        UPDATE summary_sources SET complete=complete WHERE id=new.id;
      END;
      CREATE TRIGGER IF NOT EXISTS summaryHeldInsert AFTER INSERT ON annoyance_matches BEGIN
        \(summarySourceSQL(where: "id=new.message_id"))
      END;
      CREATE TRIGGER IF NOT EXISTS summaryHeldDelete AFTER DELETE ON annoyance_matches BEGIN
        \(summarySourceSQL(where: "id=old.message_id"))
      END;
      CREATE TRIGGER IF NOT EXISTS summarySentCopies AFTER UPDATE OF sent ON conversation_tokens
      WHEN old.sent!=new.sent BEGIN
        \(summarySourceSQL(where: "account=new.account AND wire_id=new.token"))
      END;
      CREATE TRIGGER IF NOT EXISTS summarySentFolderInserted AFTER INSERT ON conversation_folder_roles
      WHEN new.sent=1 BEGIN
        \(summarySourceSQL(where: "account=new.account AND folder=new.folder AND archive_excluded=1"))
      END;
      CREATE TRIGGER IF NOT EXISTS summarySentFolderChanged AFTER UPDATE OF sent ON conversation_folder_roles
      WHEN old.sent!=new.sent BEGIN
        \(summarySourceSQL(where: "account=new.account AND folder=new.folder AND archive_excluded=1"))
        DELETE FROM summary_sources WHERE id IN (SELECT id FROM messages WHERE account=new.account
          AND folder=new.folder AND archive_excluded=1 AND NOT (\(summaryEligible)));
      END;
      CREATE TRIGGER IF NOT EXISTS summaryPromptChanged BEFORE INSERT ON documents
      WHEN new.bucket='account' AND EXISTS(SELECT 1 FROM documents d WHERE d.bucket=new.bucket AND d.key=new.key
        AND CASE WHEN json_valid(CAST(d.value AS TEXT)) AND json_valid(CAST(new.value AS TEXT)) THEN
          json_extract(CAST(d.value AS TEXT),'$.settings.summaryBasePrompt') IS NOT
          json_extract(CAST(new.value AS TEXT),'$.settings.summaryBasePrompt') ELSE d.value IS NOT new.value END)
      BEGIN
        UPDATE mail_summaries SET pending=1,retry=0,summary=NULL,latest=NULL,revision=hex(randomblob(16))
          WHERE account=upper(new.key);
      END;
      """)
  }

  static func installSummarySourceTriggers(_ db: Database) throws {
    // Whichever folder copy changes, use the logical turn's earliest timestamp. A later
    // copy of a previously summarized message still invalidates its recap. Ties are
    // ambiguous so only strictly later, still-unpublished evidence can retain a preview.
    func retainedRecap(_ source: String) -> String {
      """
      CASE WHEN summary IS NOT NULL AND \(source).stamp>latest_stamp AND \(source).logical!=latest
        AND NOT EXISTS(SELECT 1 FROM summary_sources s WHERE s.account=\(source).account
          AND s.thread=\(source).thread AND s.held=\(source).held AND s.logical=\(source).logical
          AND s.stamp<=mail_summaries.latest_stamp) THEN summary END
      """
    }

    func enroll(_ kind: SummaryKind) -> String {
      let key = kind == .message ? "logical" : "thread"
      // Another physical copy can satisfy an existing message job. A new thread member
      // invalidates its recap. The old result cannot be reused as context after a boundary change.
      let changes = kind == .message ? """
        pending=CASE WHEN cached=0 AND excluded.cached=1 AND pending=2 THEN 1 ELSE pending END
        """ : """
        pending=1,retry=0,revision=hex(randomblob(16)),
        summary=\(retainedRecap("new"))
        """
      return """
        INSERT INTO mail_summaries(kind,account,scope,held,historical,stamp,cached)
        VALUES(\(kind.rawValue),new.account,new.\(key),new.held,new.historical,new.stamp,new.complete)
        ON CONFLICT(kind,account,scope,held) DO UPDATE SET historical=MIN(historical,excluded.historical),
          stamp=MAX(stamp,excluded.stamp),cached=MAX(cached,excluded.cached),\(changes);
        """
    }
    func withdraw(_ kind: SummaryKind) -> String {
      let key = kind == .message ? "logical" : "thread"
      let scope = "kind=\(kind.rawValue) AND account=old.account AND scope=old.\(key) AND held=old.held"
      let previous = kind == .conversation ? retainedRecap("old") : "NULL"
      return """
        DELETE FROM mail_summaries WHERE \(scope) AND NOT EXISTS(
          SELECT 1 FROM summary_sources WHERE account=old.account AND \(key)=old.\(key) AND held=old.held);
        UPDATE mail_summaries SET pending=1,retry=0,summary=\(previous),revision=hex(randomblob(16))
          WHERE \(scope);
        """
    }
    let add = enroll(.message) + "\n" + enroll(.conversation)
    let remove = withdraw(.message) + "\n" + withdraw(.conversation)
    try db.execute("""
      DROP TRIGGER IF EXISTS summarySourceInserted;
      DROP TRIGGER IF EXISTS summarySourceChanged;
      DROP TRIGGER IF EXISTS summarySourceRemoved;
      CREATE TRIGGER summarySourceInserted AFTER INSERT ON summary_sources BEGIN \(add) END;
      CREATE TRIGGER summarySourceRemoved AFTER DELETE ON summary_sources BEGIN \(remove) END;
      CREATE TRIGGER summarySourceChanged AFTER UPDATE ON summary_sources BEGIN
        \(enroll(.message))
        -- Hydration may replace a provisional local key with the wire Message-ID.
        -- Carry this request forward within the same account and visibility boundary.
        UPDATE mail_summaries SET priority=MAX(priority,coalesce((SELECT priority FROM mail_summaries
          WHERE kind=0 AND account=old.account AND scope=old.logical AND held=old.held),0))
        WHERE old.logical!=new.logical AND old.account=new.account AND old.held=new.held
          AND kind=0 AND account=new.account AND scope=new.logical AND held=new.held AND pending!=0;
        \(withdraw(.message)) \(withdraw(.conversation)) \(enroll(.conversation))
      END;
      """)
  }

  private static let summaryEligible = """
    conversation_draft=0 AND (archive_excluded=0 OR ((\(sentEvidenceSQL)) AND
      coalesce((SELECT r.sent FROM conversation_folder_roles r WHERE r.account=messages.account
        AND r.folder=messages.folder),lower(folder)='sent')))
    """

  private static func summarySourceSQL(where condition: String, backfill: Bool = false) -> String {
    let columns = ["account","logical","thread","held","stamp","complete","sent"]
    let update = columns.map { "\($0)=excluded.\($0)" }.joined(separator: ",")
    let changed = columns.map { "\($0) IS NOT excluded.\($0)" }.joined(separator: " OR ")
    let conflict = backfill ? "DO NOTHING" : "DO UPDATE SET \(update) WHERE \(changed)"
    return """
      INSERT INTO summary_sources(id,account,logical,thread,held,historical,stamp,complete,sent)
      SELECT id,account,coalesce('wire:'||wire_id,'local:'||id),thread,(\(annoyanceDispositionSQL))=1,
        \(backfill ? "1" : "historical"),stamp,complete,\(sentEvidenceSQL)
      FROM messages WHERE \(condition) AND \(summaryEligible) ON CONFLICT(id) \(conflict);
      """
  }

  private func backfillSummarySources() throws {
    guard let range = try db.query("SELECT cursor,last FROM summary_backfill", [], map: {
      (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1))
    }).first else { return }
    let ids = try db.query("SELECT rowid FROM messages WHERE rowid>? AND rowid<=? ORDER BY rowid LIMIT 128",
                           [.number(range.0), .number(range.1)]) { sqlite3_column_int64($0, 0) }
    if let end = ids.last {
      try db.run(Self.summarySourceSQL(where: "rowid>? AND rowid<=?", backfill: true), [.number(range.0), .number(end)])
      try db.run("UPDATE summary_backfill SET cursor=?", [.number(end)])
    }
    if ids.count < 128 || ids.last == range.1 { try db.run("DELETE FROM summary_backfill") }
  }

  /// Promote a snapshot of the visible thread's eligible logical messages. A later arrival
  /// gets its own rank only if the owner promotes the thread again.
  public func promoteMailSummaries(for anchorID: String, held: Bool) throws -> Int {
    try db.transaction {
      guard let anchor = try message(anchorID), !anchor.isConversationDraft, anchor.isAnnoyanceHeld == held else { return 0 }
      let scope: [Cell] = [.text(anchor.location.account.uuidString), .text(anchor.thread), .number(held ? 1 : 0)]
      // On an older cache the incremental summary backfill may not have reached this thread.
      try db.run(Self.summarySourceSQL(where: """
        account=? AND thread=? AND id NOT IN (SELECT id FROM summary_sources)
        AND ((\(Self.annoyanceDispositionSQL))=1)=?
        """, backfill: true), scope)
      let rank = try db.query("SELECT coalesce(MAX(priority),0)+1 FROM mail_summaries WHERE priority>0", []) {
        sqlite3_column_int64($0, 0)
      }[0]
      try db.run("""
        UPDATE mail_summaries SET priority=?
        WHERE pending!=0 AND (kind,account,scope,held) IN
          (SELECT 0,account,logical,held FROM summary_sources WHERE account=? AND thread=? AND held=?)
        """, [.number(rank)] + scope)
      return Int(sqlite3_changes(db.handle))
    }
  }

  public func nextPromotedMailSummary(now: Date, cachedOnly: Bool) throws -> MailSummaryWork? {
    try db.transaction { try promotedSummaryWork(now: now, cachedOnly: cachedOnly) }
  }

  private static let summaryPriorityOrder = "priority DESC,stamp DESC,account,scope,held"

  private static func runnablePromotion(cachedOnly: Bool) -> String {
    "priority>0 AND (pending=1 OR (pending=2 AND retry<=?1)) " + (cachedOnly ? "AND cached=1" : "")
  }

  public func mailSummaryQueueProgress(for anchorID: String, held: Bool, now: Date,
                                       cachedOnly: Bool) throws -> MailSummaryQueueProgress? {
    let visibility = Cell.number(held ? 1 : 0)
    return try db.transaction(readOnly: true) {
      guard let (account, thread) = try db.query("""
        SELECT account,thread FROM messages WHERE id=? AND conversation_draft=0
          AND ((\(Self.annoyanceDispositionSQL))=1)=?
        """, [.text(anchorID), visibility], map: { (string($0,0), string($0,1)) }).first else { return nil }
      let runnable = Self.runnablePromotion(cachedOnly: cachedOnly)
      // Use indexed thread membership even when legacy headers are awaiting summary backfill.
      // The correlated count only runs if this thread has a runnable job in the priority lane.
      return try db.query("""
        WITH members AS (
          SELECT DISTINCT coalesce('wire:'||wire_id,'local:'||id) AS logical FROM messages
          WHERE account=?2 AND thread=?3 AND \(Self.summaryEligible) AND ((\(Self.annoyanceDispositionSQL))=1)=?4
        ), jobs AS (
          SELECT d.pending,d.priority,d.retry,d.cached,d.stamp,d.account,d.scope,d.held
          FROM members m LEFT JOIN mail_summaries d
            ON d.kind=0 AND d.account=?2 AND d.scope=m.logical AND d.held=?4
        ), head AS (
          SELECT * FROM jobs WHERE \(runnable) ORDER BY \(Self.summaryPriorityOrder) LIMIT 1
        )
        SELECT COUNT(*),COUNT(*) FILTER (WHERE pending=0),COUNT(*) FILTER (WHERE pending!=0 AND priority>0),
          (SELECT (SELECT COUNT(*) FROM mail_summaries WHERE \(runnable) AND priority>=head.priority AND
            (priority>head.priority OR stamp>head.stamp OR
              (stamp=head.stamp AND (account,scope,held)<(head.account,head.scope,head.held))))
           FROM head),
          CASE WHEN COUNT(*) FILTER (WHERE coalesce(pending,1)!=0)=COUNT(*) FILTER (WHERE pending=2 AND retry>?1)
            THEN MIN(retry) FILTER (WHERE pending=2) END
        FROM jobs
        """, [.number(Int64(now.timeIntervalSince1970)), .text(account), .text(thread), visibility]) { row in
        let ahead = sqlite3_column_type(row,3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(row,3))
        let retry = sqlite3_column_type(row,4) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(row,4))
        return MailSummaryQueueProgress(total: Int(sqlite3_column_int64(row,0)), ready: Int(sqlite3_column_int64(row,1)),
                                        promoted: Int(sqlite3_column_int64(row,2)), ahead: ahead, retryAt: retry)
      }.first
    }
  }

  private func promotedSummaryWork(now: Date, cachedOnly: Bool) throws -> MailSummaryWork? {
    // Include a due retry immediately, even when the ordinary retry batch has a backlog.
    let next = """
      SELECT kind,account,scope,held,revision,historical,stamp,pending FROM mail_summaries
      WHERE \(Self.runnablePromotion(cachedOnly: cachedOnly))
      ORDER BY \(Self.summaryPriorityOrder) LIMIT 1
      """
    return try summaryWork(next: next, bindings: [.number(Int64(now.timeIntervalSince1970))], cachedOnly: cachedOnly)
  }

  public func nextMailSummary(now: Date, cachedOnly: Bool, includeHistorical: Bool, readerMessageIDs: [String]) throws -> MailSummaryWork? {
    try db.transaction {
      if let promoted = try promotedSummaryWork(now: now, cachedOnly: cachedOnly) { return promoted }
      if includeHistorical { try backfillSummarySources() }
      let columns = "kind,account,scope,held,revision,historical,stamp,pending"
      let available = "pending=1 " + (cachedOnly ? "AND cached=1" : "")
      let queue = """
        SELECT \(columns),1 AS priority FROM mail_summaries WHERE \(available) \(includeHistorical ? "" : "AND historical=0")
        ORDER BY historical,stamp DESC,kind,account,scope,held LIMIT 1
        """
      var next = queue
      let ids = readerMessageIDs.prefix(8).map { Cell.text($0) }
      var bindings: [Cell] = []
      if let first = ids.first {
        let slots = Array(repeating: "?", count: ids.count).joined(separator: ",")
        // A pre-upgrade thread can be opened before its archive backfill reaches these rows.
        try db.run(Self.summarySourceSQL(where: "id IN (\(slots)) AND id NOT IN (SELECT id FROM summary_sources)", backfill: true), ids)
        // Compare the indexed head of the regular queue with a handful of sidebar messages.
        // New arrivals keep precedence over older mail. Retry, visibility and cache boundaries
        // still apply to every selected physical copy's logical job.
        next = """
          SELECT * FROM (\(queue))
          UNION ALL SELECT d.kind,d.account,d.scope,d.held,d.revision,d.historical,d.stamp,d.pending,
            CASE WHEN s.id=? THEN -1 ELSE 0 END AS priority
            FROM summary_sources s JOIN mail_summaries d ON d.kind=0 AND d.account=s.account
              AND d.scope=s.logical AND d.held=s.held
            WHERE s.id IN (\(slots)) AND d.pending=1 \(cachedOnly ? "AND d.cached=1" : "")
          ORDER BY historical,priority,stamp DESC,kind,account,scope,held LIMIT 1
          """
        bindings = [first] + ids
      }
      try db.run("""
        UPDATE mail_summaries SET pending=1,retry=0 WHERE (kind,account,scope,held) IN
          (SELECT kind,account,scope,held FROM mail_summaries WHERE pending=2 AND retry<=? ORDER BY retry LIMIT 32)
        """, [.number(Int64(now.timeIntervalSince1970))])
      return try summaryWork(next: next, bindings: bindings, cachedOnly: cachedOnly)
    }
  }

  private func summaryWork(next: String, bindings: [Cell], cachedOnly: Bool) throws -> MailSummaryWork? {
    // Copy removal can leave a cached candidate without a body. Bound the number
    // of such queue repairs in one transaction so sync can keep writing new arrivals.
    for _ in 0..<32 {
      guard let (key, deferred) = try db.query(next, bindings, map: { row in
        guard let kind = SummaryKind(rawValue: sqlite3_column_int64(row,0)),
              let account = UUID(uuidString: string(row,1)) else { throw StoreError("Invalid mail summary job.") }
        let key = SummaryKey(kind: kind, account: account, scope: string(row,2), held: sqlite3_column_int64(row,3),
                          revision: string(row,4), historical: sqlite3_column_int(row,5) != 0)
        return (key, sqlite3_column_int(row,7) == 2)
      }).first else { return nil }
      // A promoted retry was selected only after its deadline; restore the normal
      // pending state before resolving the body or committing a result.
      if deferred {
        try db.run("""
          UPDATE mail_summaries SET pending=1,retry=0
          WHERE kind=? AND account=? AND scope=? AND held=? AND revision=? AND pending=2
          """, key.jobBindings)
      }
      let work: MailSummaryWork?
      switch key.kind {
      case .message:
        work = try summaryRepresentative(key.scopeBindings).map { .message(.init(message: $0, key: key)) }
      case .conversation:
        work = try conversationWork(key).map(MailSummaryWork.conversation)
      }
      guard let work else {
        try db.run("DELETE FROM mail_summaries WHERE \(Self.summaryJobPredicate)", key.jobBindings)
        continue
      }
      if cachedOnly {
        let cached: Bool
        switch work {
        case let .message(w): cached = w.message.complete
        case let .conversation(w): cached = w.messages.allSatisfy(\.complete)
        }
        if !cached {
          try db.run("UPDATE mail_summaries SET cached=0 WHERE \(Self.summaryJobPredicate)", key.jobBindings)
          continue
        }
      }
      return work
    }
    return nil
  }

  private static let summaryJobPredicate = "kind=? AND account=? AND scope=? AND held=? AND revision=? AND pending=1"

  private func summaryRepresentative(_ bindings: [Cell]) throws -> IndexedMessage? {
    let id = try db.query("""
      SELECT id FROM summary_sources WHERE account=? AND logical=? AND held=?
      ORDER BY complete DESC,stamp,id LIMIT 1
      """, bindings) { string($0,0) }.first
    return try id.flatMap(message)
  }

  private func conversationWork(_ key: SummaryKey) throws -> MailConversationSummaryWork? {
    // Limit expensive evidence reads to the most recent eight distinct turns. All folder
    // copies of a wire message have the same canonical position (its earliest copy).
    let members = try db.query("""
      SELECT logical,stamp FROM (
        SELECT logical,stamp,id,row_number() OVER (PARTITION BY logical ORDER BY stamp,id) AS position
        FROM summary_sources WHERE account=? AND thread=? AND held=?)
      WHERE position=1 ORDER BY stamp DESC,id DESC LIMIT 9
      """, key.scopeBindings) { (string($0,0), sqlite3_column_int64($0,1)) }
    guard let latest = members.first else { return nil }
    var messages: [IndexedMessage] = []
    for (id, _) in members.prefix(8).reversed() {
      if let row = try summaryRepresentative([.text(key.account.uuidString),.text(id),.number(key.held)]) {
        messages.append(row)
      }
    }
    let single: String?
    if members.count == 1 {
      single = try db.query("""
        SELECT summary FROM mail_summaries WHERE kind=0 AND account=? AND scope=? AND held=? AND summary IS NOT NULL
        """, [.text(key.account.uuidString),.text(latest.0),.number(key.held)]) { string($0,0) }.first
    } else { single = nil }
    return MailConversationSummaryWork(messages: messages, hasEarlierMessages: members.count > 8,
                                        singleMessageSummary: single, key: key, latestLogical: latest.0, latestStamp: latest.1)
  }

  @discardableResult public func finishMailSummary(_ work: MailSummaryWork, summary: String) throws -> Bool {
    try finishMailSummary(work, summary: summary, localNote: nil)
  }

  @discardableResult public func finishMailSummary(_ work: MailSummaryWork, summary: String,
                                                    localNote: LocalMailNote?) throws -> Bool {
    let text = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return false }
    return try db.transaction {
      let latest: [Cell]
      switch work {
      case .message: latest = [.null, .null]
      case let .conversation(thread): latest = [.text(thread.latestLogical), .number(thread.latestStamp)]
      }
      try db.run("""
        UPDATE mail_summaries SET summary=?,latest=?,latest_stamp=?,pending=0,retry=0,priority=0
        WHERE \(Self.summaryJobPredicate)
        """, [.text(text)] + latest + work.key.jobBindings)
      guard sqlite3_changes(db.handle) == 1 else { return false }
      if case let .message(turn) = work {
        let key = turn.key
        if key.held == 0, let localNote {
          try recordLocalNote(turn.message, revision: key.revision, note: localNote)
        }
        // A one-message thread has exactly the same evidence as the message. Publish both
        // results atomically and retire any redundant recap job for this scope.
        try db.run("""
          UPDATE mail_summaries SET summary=?,latest=?,latest_stamp=?,pending=0,retry=0,revision=hex(randomblob(16))
          WHERE kind=1 AND account=? AND scope=? AND held=? AND NOT EXISTS(
            SELECT 1 FROM summary_sources WHERE account=? AND thread=? AND held=? AND logical!=?)
          """, [.text(text),.text(key.scope),.number(turn.message.timestamp)] +
                [.text(key.account.uuidString),.text(turn.message.thread),.number(key.held)] +
                [.text(key.account.uuidString),.text(turn.message.thread),.number(key.held),.text(key.scope)])
      }
      return true
    }
  }

  public func deferMailSummary(_ work: MailSummaryWork, until: Date) throws {
    try db.run("""
      UPDATE mail_summaries SET pending=2,retry=?,revision=hex(randomblob(16)) WHERE \(Self.summaryJobPredicate)
      """, [.number(Int64(until.timeIntervalSince1970))] + work.key.jobBindings)
  }

  public func cachedMailSummaries(for row: IndexedMessage) throws -> CachedMailSummaries {
    try db.query("""
      SELECT d.summary,c.summary,CASE WHEN c.pending=0 AND c.latest=s.logical THEN c.summary END,
        c.pending!=0 FROM summary_sources s
      LEFT JOIN mail_summaries d ON d.kind=0 AND d.account=s.account AND d.scope=s.logical AND d.held=s.held
      LEFT JOIN mail_summaries c ON c.kind=1 AND c.account=s.account AND c.scope=s.thread AND c.held=s.held
      WHERE s.id=? AND s.account=? AND s.thread=? AND s.held=?
      """, [.text(row.id), .text(row.location.account.uuidString), .text(row.thread), .number(row.isAnnoyanceHeld ? 1 : 0)]) { record in
        func value(_ i: Int32) -> String? { sqlite3_column_type(record,i) == SQLITE_NULL ? nil : string(record,i) }
        return CachedMailSummaries(message: value(0), conversation: value(1), conversationThroughMessage: value(2),
                                   conversationPending: sqlite3_column_int(record,3) != 0)
      }.first ?? CachedMailSummaries(message: nil, conversation: nil, conversationThroughMessage: nil, conversationPending: false)
  }

  /// Collect the current visible headers and their saved notes together on the store actor.
  /// A pending job also supplies the key of the logical message, including alternate folder copies.
  public func readerConversation(_ anchor: IndexedMessage) throws -> ReaderConversationSnapshot {
    let rows = try conversationMembers(anchor)
    guard let selected = rows.first(where: { $0.id == anchor.id }) else {
      return ReaderConversationSnapshot(members: [], anchorSummary: nil)
    }
    // An older archive may still be backfilling summary_sources. Derive the same key
    // from eligible headers so the first completed note also reaches an already-open row.
    let notes = try db.query("""
      WITH eligible AS (SELECT id,account,coalesce('wire:'||wire_id,'local:'||id) AS logical FROM messages
        WHERE account=? AND thread=? AND \(Self.summaryEligible))
      SELECT e.id,e.logical,d.summary FROM eligible e LEFT JOIN mail_summaries d
        ON d.kind=0 AND d.account=e.account AND d.scope=e.logical AND d.held=?
      """, [.text(selected.location.account.uuidString), .text(selected.thread), .number(selected.isAnnoyanceHeld ? 1 : 0)]) {
        (string($0,0), (key: string($0,1), summary: sqlite3_column_type($0,2) == SQLITE_NULL ? nil : string($0,2)))
      }
    let byID = Dictionary(uniqueKeysWithValues: notes)
    return ReaderConversationSnapshot(members: rows.map { row in
      let note = byID[row.id]
      return (row, note?.key, note?.summary)
    }, anchorSummary: try cachedMailSummaries(for: selected))
  }
}
