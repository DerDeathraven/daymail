import Foundation
import SQLite3

public enum ProfileKind: String, Codable, Hashable, Sendable {
  case person, company, newsletter
}

public struct ProfileParticipant: Hashable, Sendable {
  public let address, displayName: String
  public let kind: ProfileKind
  public let detail: String
  public let organizationKey, authenticatedDomain: String?

  public init(address: String, displayName: String, kind: ProfileKind = .person, detail: String = "",
              organizationKey: String? = nil, authenticatedDomain: String? = nil) {
    self.address = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    self.displayName = displayName
    self.kind = kind
    self.detail = detail
    self.organizationKey = organizationKey
    self.authenticatedDomain = authenticatedDomain
  }

  fileprivate var companyKey: String {
    organizationKey.map { "domain:" + $0.lowercased() } ?? "address:" + address
  }
}

public struct ProfileInteraction: Hashable, Sendable {
  public let messageID: String
  public let date: Date
  public let subject, summary, thread: String
  public let sent: Bool
  /// Present only on reply lookups, so the caller can verify the source's actual audience.
  public let recipientHeader: Data?
}

public struct ProfileStatistics: Hashable, Sendable {
  public let received: Int
  public let firstReceived, lastReceived, updated: Date
}

public struct StoredContactProfile: Hashable, Sendable {
  public let participant: ProfileParticipant
  public let history: [ProfileInteraction]
  public let statistics: ProfileStatistics?
}

public struct ProfileIndexWork: Sendable {
  public let message: IndexedMessage
  fileprivate let revision: Int64
}

public struct ProfileSummaryWork: Sendable {
  public let message: IndexedMessage
  public let participant: ProfileParticipant
  fileprivate let logical: String
  fileprivate let revision, sourceRevision: Int64
}

extension MessageStore {
  static func migrateProfiles(_ db: Database) throws {
    // Defer reading old headers, bodies and assessments to bounded background batches.
    try db.execute("""
      CREATE TABLE IF NOT EXISTS profile_backfill(cursor INTEGER NOT NULL, last INTEGER NOT NULL);
      INSERT INTO profile_backfill SELECT 0,MAX(rowid) FROM messages HAVING MAX(rowid)>0
        AND NOT EXISTS(SELECT 1 FROM profile_backfill);
      CREATE TABLE IF NOT EXISTS profile_work(
        id TEXT PRIMARY KEY NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
        revision INTEGER NOT NULL DEFAULT 1, pending INTEGER NOT NULL DEFAULT 1,
        content_changed INTEGER NOT NULL DEFAULT 0, historical INTEGER NOT NULL, stamp INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS profilePending ON profile_work(historical,stamp DESC,id) WHERE pending=1;
      CREATE TABLE IF NOT EXISTS profile_sources(
        id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE, address TEXT NOT NULL,
        account TEXT NOT NULL, logical TEXT NOT NULL, stamp INTEGER NOT NULL, complete INTEGER NOT NULL,
        sent INTEGER NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, detail TEXT NOT NULL,
        domain TEXT, authenticated TEXT, company_key TEXT,
        PRIMARY KEY(id,address)) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS profileSourceContact ON profile_sources(account,address,stamp DESC,id);
      CREATE INDEX IF NOT EXISTS profileRecentSender ON profile_sources(account,address,stamp DESC,id) WHERE sent=0;
      CREATE INDEX IF NOT EXISTS profileKnownName ON profile_sources(account,address,kind,stamp DESC,id)
        WHERE sent=0 AND name!='' AND lower(name)!=address;
      CREATE INDEX IF NOT EXISTS profileKnownDetail ON profile_sources(account,address,kind,stamp DESC,id)
        WHERE sent=0 AND detail!='';
      CREATE INDEX IF NOT EXISTS profileSourceTurn ON profile_sources(account,address,logical,kind,complete DESC,id);
      CREATE INDEX IF NOT EXISTS profileSourceCompany ON profile_sources(account,company_key,logical,stamp)
        WHERE company_key IS NOT NULL AND sent=0;
      CREATE INDEX IF NOT EXISTS profileSourceSenderCount ON profile_sources(account,address,logical,stamp)
        WHERE kind!='person' AND sent=0;
      CREATE TABLE IF NOT EXISTS profile_turns(
        account TEXT NOT NULL, address TEXT NOT NULL, logical TEXT NOT NULL, stamp INTEGER NOT NULL,
        historical INTEGER NOT NULL, cached INTEGER NOT NULL, summary TEXT, pending INTEGER NOT NULL DEFAULT 1,
        revision INTEGER NOT NULL DEFAULT 1, retry INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY(account,address,logical)) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS profileHistory ON profile_turns(account,address,stamp DESC,logical)
        WHERE summary IS NOT NULL;
      CREATE INDEX IF NOT EXISTS profileSummaryQueue ON profile_turns(historical,stamp DESC,account,address,logical)
        WHERE pending=1;
      CREATE INDEX IF NOT EXISTS profileCachedSummaryQueue ON profile_turns(historical,stamp DESC,account,address,logical)
        WHERE pending=1 AND cached=1;
      CREATE INDEX IF NOT EXISTS profileDeferredSummary ON profile_turns(retry) WHERE pending=2;
      CREATE TABLE IF NOT EXISTS profile_statistics(account TEXT NOT NULL, company_key TEXT NOT NULL,
        received INTEGER NOT NULL DEFAULT 0, first INTEGER, last INTEGER, updated INTEGER, due INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY(account,company_key)) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS dueProfileStatistics ON profile_statistics(due);
      CREATE TRIGGER IF NOT EXISTS insertProfileWork AFTER INSERT ON messages BEGIN
        INSERT INTO profile_work(id,historical,stamp) VALUES(new.id,new.historical,new.stamp);
      END;
      CREATE TRIGGER IF NOT EXISTS deleteProfileTurn AFTER DELETE ON profile_sources WHEN old.kind='person' BEGIN
        DELETE FROM profile_turns WHERE account=old.account AND address=old.address AND logical=old.logical
          AND NOT EXISTS(SELECT 1 FROM profile_sources WHERE account=old.account AND address=old.address
                         AND logical=old.logical AND kind='person');
        UPDATE profile_turns SET cached=EXISTS(SELECT 1 FROM profile_sources WHERE account=old.account
          AND address=old.address AND logical=old.logical AND kind='person' AND complete=1)
          WHERE account=old.account AND address=old.address AND logical=old.logical AND old.complete=1;
      END;
      PRAGMA user_version=8;
      """)
    let columns = ["account", "folder", "header", "wire_id", "conversation_sent", "conversation_draft",
                   "complete", "smart_tags", "archive_excluded", "risk_band", "analysis"]
    let changed = columns.map { "old." + $0 + " IS NOT new." + $0 }.joined(separator: " OR ")
    try db.execute("""
      CREATE TRIGGER IF NOT EXISTS updateProfileWork AFTER UPDATE OF \(columns.joined(separator: ",")) ON messages
      WHEN \(changed) BEGIN
        INSERT INTO profile_work(id,historical,stamp) VALUES(new.id,new.historical,new.stamp)
        ON CONFLICT(id) DO UPDATE SET revision=revision+1,pending=1;
        DELETE FROM profile_sources WHERE id=new.id AND
          (old.account!=new.account OR new.conversation_draft=1 OR (new.archive_excluded=1 AND new.conversation_sent=0));
      END;
      CREATE INDEX IF NOT EXISTS profileWire ON messages(account,wire_id) WHERE wire_id IS NOT NULL;
      CREATE TRIGGER IF NOT EXISTS profileSentCopies AFTER UPDATE OF sent ON conversation_tokens
      WHEN new.sent!=old.sent BEGIN
        INSERT INTO profile_work(id,historical,stamp) SELECT id,historical,stamp FROM messages
          WHERE account=new.account AND wire_id=new.token
          ON CONFLICT(id) DO UPDATE SET revision=revision+1,pending=1;
      END;
      CREATE TRIGGER IF NOT EXISTS profileBodyChanged AFTER UPDATE OF payload ON bodies BEGIN
        UPDATE profile_work SET revision=revision+1,pending=1,content_changed=1 WHERE id=new.id;
      END;
      """)
    // Account journal writes use INSERT OR REPLACE. Compare with the prior configuration in
    // the same transaction so a crash cannot leave receiver trust or recipient ownership stale.
    let settings = ["address", "username", "trustedAuthService", "sentFolder", "draftsFolder"]
    let different = settings.map { key in
      "json_extract(CAST(d.value AS TEXT),'$.settings." + key + "') IS NOT "
        + "json_extract(CAST(new.value AS TEXT),'$.settings." + key + "')"
    }.joined(separator: " OR ")
    try db.execute("""
      CREATE TRIGGER IF NOT EXISTS profileAccountSettings BEFORE INSERT ON documents
      WHEN new.bucket='account' AND EXISTS(
        SELECT 1 FROM documents d WHERE d.bucket=new.bucket AND d.key=new.key AND CASE
        WHEN json_valid(CAST(d.value AS TEXT)) AND json_valid(CAST(new.value AS TEXT)) THEN (\(different))
        ELSE d.value IS NOT new.value END)
      BEGIN
        UPDATE profile_sources SET authenticated=NULL WHERE account=upper(new.key) AND authenticated IS NOT NULL;
        INSERT INTO profile_work(id,historical,stamp) SELECT id,historical,stamp FROM messages WHERE account=upper(new.key)
          ON CONFLICT(id) DO UPDATE SET revision=revision+1,pending=1;
      END;
      """)
  }

  public func profileIndexBatch(limit: Int) throws -> [ProfileIndexWork] {
    guard limit > 0 else { return [] }
    let count = min(limit, 500)
    return try db.transaction {
      // New arrivals can be processed even during migration of a large existing archive.
      if let range = try db.query("SELECT cursor,last FROM profile_backfill", [], map: {
        (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1))
      }).first {
        let keys = try db.query("""
          SELECT rowid FROM messages WHERE rowid>? AND rowid<=? ORDER BY rowid LIMIT ?
          """, [.number(range.0), .number(range.1), .number(Int64(count))]) { sqlite3_column_int64($0, 0) }
        if let end = keys.last {
          try db.run("""
            INSERT OR IGNORE INTO profile_work(id,historical,stamp)
            SELECT id,historical,stamp FROM messages WHERE rowid>? AND rowid<=?
            """, [.number(range.0), .number(end)])
          try db.run("UPDATE profile_backfill SET cursor=?", [.number(end)])
        }
        if keys.count < count || keys.last == range.1 { try db.execute("DELETE FROM profile_backfill") }
      }
      let rows = try db.query("""
        SELECT id,revision FROM profile_work WHERE pending=1 ORDER BY historical,stamp DESC,id LIMIT ?
        """, [.number(Int64(count))]) { (string($0, 0), sqlite3_column_int64($0, 1)) }
      return try rows.compactMap { id, revision in
        try message(id).map { ProfileIndexWork(message: $0, revision: revision) }
      }
    }
  }

  @discardableResult public func finishProfileIndex(_ work: ProfileIndexWork,
                                                     participants: [ProfileParticipant]) throws -> Bool {
    let m = work.message
    let account = m.location.account.uuidString
    let logical = m.wireID.map { "wire:" + $0 } ?? "local:" + m.id
    return try db.transaction {
      let job: [Cell] = [.text(m.id), .number(work.revision)]
      guard let contentChanged = try db.query("""
        SELECT content_changed FROM profile_work WHERE id=? AND revision=? AND pending=1
        """, job, map: { sqlite3_column_int($0, 0) != 0 }).first else { return false }
      let allowed = !m.isConversationDraft && (!m.archiveExcluded || m.isConversationSent)
      let people = allowed ? participants.filter { !$0.address.isEmpty } : []
      var old = Set(try db.query("SELECT address FROM profile_sources WHERE id=?", [.text(m.id)]) { string($0, 0) })
      for p in people {
        let keys: [Cell] = [.text(account), .text(p.address), .text(logical)]
        let source: [Cell] = [.text(m.id), .text(p.address)]
        // When an address is reclassified or gains a wire ID, retire its old logical turn.
        try db.run("""
          DELETE FROM profile_sources WHERE id=? AND address=? AND (account!=? OR logical!=? OR kind!=?)
          """, source + [.text(account), .text(logical), .text(p.kind.rawValue)])
        let existing = old.remove(p.address) != nil
        try db.run("""
          INSERT INTO profile_sources(id,address,account,logical,stamp,complete,sent,kind,name,detail,domain,authenticated,company_key)
          VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id,address) DO UPDATE SET stamp=excluded.stamp,
          complete=excluded.complete,sent=excluded.sent,name=excluded.name,detail=excluded.detail,
          domain=excluded.domain,authenticated=excluded.authenticated,company_key=excluded.company_key
          """, source + [.text(account), .text(logical), .number(m.timestamp), .number(m.complete ? 1 : 0),
                         .number(m.isConversationSent ? 1 : 0), .text(p.kind.rawValue), .text(p.displayName), .text(p.detail),
                         p.organizationKey.map(Cell.text) ?? .null, p.authenticatedDomain.map(Cell.text) ?? .null,
                         p.kind == .person ? .null : .text(p.companyKey)])
        if p.kind == .person {
          try db.run("""
            INSERT INTO profile_turns(account,address,logical,stamp,historical,cached) VALUES(?,?,?,?,?,?)
            ON CONFLICT(account,address,logical) DO UPDATE SET historical=MIN(historical,excluded.historical),
              stamp=MIN(stamp,excluded.stamp),cached=MAX(cached,excluded.cached),
              pending=CASE WHEN cached=0 AND excluded.cached=1 AND pending=2 THEN 1 ELSE pending END,
              retry=CASE WHEN cached=0 AND excluded.cached=1 AND pending=2 THEN 0 ELSE retry END
            """, keys + [.number(m.timestamp), .number(m.historical ? 1 : 0), .number(m.complete ? 1 : 0)])
          if contentChanged && existing {
            try db.run("""
              UPDATE profile_turns SET pending=1,revision=revision+1,retry=0 WHERE account=? AND address=? AND logical=?
              """, keys)
          }
        } else if !m.isConversationSent {
          let addressKey = "address:" + p.address
          let groups = p.organizationKey == nil ? [addressKey] : [addressKey, p.companyKey]
          for group in groups {
            try db.run("INSERT OR IGNORE INTO profile_statistics(account,company_key) VALUES(?,?)",
                       [.text(account), .text(group)])
          }
        }
      }
      for address in old {
        try db.run("DELETE FROM profile_sources WHERE id=? AND address=?", [.text(m.id), .text(address)])
      }
      try db.run("UPDATE profile_work SET content_changed=0,pending=0 WHERE id=? AND revision=?", job)
      return true
    }
  }

  private static let participantColumns = "address,name,kind,detail,domain,authenticated"
  private static func participant(_ row: OpaquePointer, base i: Int32 = 0, showAuth: Bool = true) -> ProfileParticipant {
    ProfileParticipant(address: string(row, i), displayName: string(row, i+1),
                       kind: ProfileKind(rawValue: string(row, i+2)) ?? .person, detail: string(row, i+3),
                       organizationKey: sqlite3_column_type(row, i+4) == SQLITE_NULL ? nil : string(row, i+4),
                       authenticatedDomain: showAuth && sqlite3_column_type(row, i+5) != SQLITE_NULL ? string(row, i+5) : nil)
  }

  public func nextProfileSummary(now: Date, cachedOnly: Bool) throws -> ProfileSummaryWork? {
    // Keep deferred jobs out of the ready queue so repeated offline or provider failures
    // do not make an idle worker walk thousands of future retry deadlines.
    try db.run("""
      UPDATE profile_turns SET pending=1,retry=0 WHERE (account,address,logical) IN (
        SELECT account,address,logical FROM profile_turns WHERE pending=2 AND retry<=? ORDER BY retry LIMIT 64)
      """, [.number(Int64(now.timeIntervalSince1970))])
    let complete = cachedOnly ? "AND s.complete=1" : ""
    let cached = cachedOnly ? "AND t.cached=1" : ""
    let queue = cachedOnly ? "profileCachedSummaryQueue" : "profileSummaryQueue"
    let candidate = try db.query("""
      SELECT t.logical,t.revision,s.id,w.revision,s.address,s.name,s.kind,s.detail,s.domain,s.authenticated
      FROM profile_turns t INDEXED BY \(queue) CROSS JOIN profile_sources s ON s.id=(
        SELECT s.id FROM profile_sources s JOIN profile_work w ON w.id=s.id AND w.pending=0
        WHERE s.account=t.account AND s.address=t.address AND s.logical=t.logical AND s.kind='person' \(complete)
        ORDER BY s.complete DESC,s.id LIMIT 1) AND s.address=t.address
      JOIN profile_work w ON w.id=s.id
      WHERE t.pending=1 \(cached) AND t.retry<=? ORDER BY t.historical,t.stamp DESC,t.account,t.address,t.logical LIMIT 1
      """, [.number(Int64(now.timeIntervalSince1970))]) {
        (string($0, 0), sqlite3_column_int64($0, 1), string($0, 2), sqlite3_column_int64($0, 3),
         Self.participant($0, base: 4))
      }.first
    guard let (logical, revision, id, sourceRevision, person) = candidate, let m = try message(id) else { return nil }
    return ProfileSummaryWork(message: m, participant: person, logical: logical, revision: revision, sourceRevision: sourceRevision)
  }

  private func writeSummary(_ update: String, _ values: [Cell], work: ProfileSummaryWork) throws -> Bool {
    try db.run("""
      UPDATE profile_turns SET \(update) WHERE account=? AND address=? AND logical=? AND revision=? AND pending=1
        AND EXISTS(SELECT 1 FROM profile_work WHERE id=? AND revision=? AND pending=0)
      """, values + [.text(work.message.location.account.uuidString), .text(work.participant.address), .text(work.logical),
                     .number(work.revision), .text(work.message.id), .number(work.sourceRevision)])
    return sqlite3_changes(db.handle) == 1
  }

  @discardableResult public func finishProfileSummary(_ work: ProfileSummaryWork, summary: String) throws -> Bool {
    try writeSummary("summary=?,pending=0,retry=0,revision=revision+1", [.text(summary)], work: work)
  }

  public func deferProfileSummary(_ work: ProfileSummaryWork, until: Date) throws {
    _ = try writeSummary("pending=2,retry=?,revision=revision+1", [.number(Int64(until.timeIntervalSince1970))], work: work)
  }

  /// Materialize a bounded number of due groups per pass. New groups are immediately eligible.
  @discardableResult public func refreshProfileStatistics(now: Date) throws -> Bool {
    let stamp = Int64(now.timeIntervalSince1970)
    let next = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now)) ?? now.addingTimeInterval(86400)
    return try db.transaction {
      // Never publish the first slice of a migration as a full day's snapshot.
      // Both readiness checks are constant-time probes even with a large archive.
      let incomplete = try db.query("""
        SELECT EXISTS(SELECT 1 FROM profile_backfill)
          OR EXISTS(SELECT 1 FROM profile_work INDEXED BY profilePending WHERE pending=1)
        """, []) { sqlite3_column_int($0, 0) != 0 }[0]
      guard !incomplete else { return false }
      let due = try db.query("SELECT account,company_key FROM profile_statistics WHERE due<=? ORDER BY due LIMIT 64",
                             [.number(stamp)]) { (string($0, 0), string($0, 1)) }
      for (account, key) in due {
        let group: [Cell] = [.text(account), .text(key)]
        // An address-scoped snapshot includes that sender's organizational mail even when
        // some deliveries also qualified for the authenticated domain snapshot.
        let byAddress = key.hasPrefix("address:")
        let scope = byAddress ? "address=? AND kind!='person'" : "company_key=?"
        let value = byAddress ? String(key.dropFirst("address:".count)) : key
        let result = try db.query("""
          SELECT COUNT(*),MIN(message_stamp),MAX(message_stamp) FROM (
            SELECT MIN(stamp) AS message_stamp FROM profile_sources
            WHERE account=? AND \(scope) AND sent=0 GROUP BY logical)
          """, [.text(account), .text(value)]) { (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1), sqlite3_column_int64($0, 2)) }[0]
        if result.0 == 0 {
          try db.run("DELETE FROM profile_statistics WHERE account=? AND company_key=?", group)
        } else {
          try db.run("""
            UPDATE profile_statistics SET received=?,first=?,last=?,updated=?,due=? WHERE account=? AND company_key=?
            """, [.number(result.0), .number(result.1), .number(result.2), .number(stamp),
                  .number(Int64(next.timeIntervalSince1970))] + group)
        }
      }
      return !due.isEmpty
    }
  }

  public func contactProfile(account: UUID, address: String, messageID: String?,
                             limit: Int) throws -> StoredContactProfile? {
    try contactProfile(account: account, address: address, messageID: messageID, limit: limit, replyTarget: nil)
  }

  public func earlierReplyInteractions(for target: IndexedMessage, address: String, limit: Int) throws -> [ProfileInteraction] {
    guard let anchor = try message(target.id), anchor.location == target.location else { return [] }
    return try contactProfile(account: anchor.location.account, address: address, messageID: anchor.id,
                              limit: limit, replyTarget: anchor)?.history ?? []
  }

  private func contactProfile(account: UUID, address: String, messageID: String?, limit: Int,
                              replyTarget: IndexedMessage?) throws -> StoredContactProfile? {
    let contact: [Cell] = [.text(account.uuidString), .text(address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())]
    var selected: ProfileParticipant?
    var selectedRecipient = false
    var logical = ""
    var cutoff = Int64.max
    if let id = messageID {
      let bind: [Cell] = [.text(id), .text(account.uuidString)]
      guard let anchor = try db.query("""
        SELECT stamp,coalesce('wire:'||wire_id,'local:'||id) FROM messages WHERE id=? AND account=?
        """, bind, map: { (sqlite3_column_int64($0, 0), string($0, 1)) }).first else { return nil }
      cutoff = anchor.0
      logical = anchor.1
      if let source = try db.query("""
        SELECT \(Self.participantColumns),sent FROM profile_sources WHERE id=? AND account=? AND address=?
        """, bind + [contact[1]], map: { (Self.participant($0), sqlite3_column_int($0, 6) != 0) }).first {
        selected = source.0
        selectedRecipient = source.1
      }
    }
    // A just-arrived header can show already prepared history while its own metadata is queued.
    // Authentication is always tied to the exact selected message.
    let asOf = contact + [.number(cutoff)]
    if selected == nil || (selectedRecipient && selected?.kind == .person) {
      let columns = Self.participantColumns
      let received = try db.query("""
        SELECT \(columns) FROM profile_sources WHERE account=? AND address=? AND stamp<=? AND sent=0
        ORDER BY stamp DESC,id LIMIT 1
        """, asOf) { Self.participant($0, showAuth: false) }.first
      // An outgoing To header identifies the mailbox. Previous mail from that mailbox
      // can identify the publication even when its address is simply "hello".
      if let received, selected == nil || received.kind != .person { selected = received }
      if selected == nil {
        selected = try db.query("""
          SELECT \(columns) FROM profile_sources WHERE account=? AND address=? AND stamp<=?
          ORDER BY stamp DESC,id LIMIT 1
          """, asOf) { Self.participant($0, showAuth: false) }.first
      }
    }
    guard var person = selected else { return nil }
    if person.kind == .person {
      let atDate = contact + [.text(person.kind.rawValue), .number(cutoff)]
      let byDate = "FROM profile_sources WHERE account=? AND address=? AND kind=? AND stamp<=? AND sent=0"
      var name = person.displayName
      if name.isEmpty || name.lowercased() == person.address {
        name = try db.query("""
          SELECT name \(byDate) AND name!='' AND lower(name)!=address ORDER BY stamp DESC,id LIMIT 1
          """, atDate) { string($0, 0) }.first ?? name
      }
      var detail = person.detail
      if detail.isEmpty {
        detail = try db.query("""
          SELECT detail \(byDate) AND detail!='' ORDER BY stamp DESC,id LIMIT 1
          """, atDate) { string($0, 0) }.first ?? detail
      }
      person = ProfileParticipant(address: person.address, displayName: name, kind: person.kind, detail: detail,
                                  organizationKey: person.organizationKey, authenticatedDomain: person.authenticatedDomain)
    }
    if person.kind != .person {
      let stats = try db.query("""
        SELECT received,first,last,updated FROM profile_statistics WHERE account=? AND company_key=? AND updated IS NOT NULL
        """, [.text(account.uuidString), .text(person.companyKey)]) { row in
          ProfileStatistics(received: Int(sqlite3_column_int64(row, 0)), firstReceived: Self.profileDate(row, 1),
                            lastReceived: Self.profileDate(row, 2), updated: Self.profileDate(row, 3))
        }.first
      return StoredContactProfile(participant: person, history: [], statistics: stats)
    }
    // Reply context supplements the current thread. Filter before LIMIT so a long thread
    // cannot crowd out the most recent prior exchange from a different subject.
    var scope = ""
    var bindings = contact + [.number(cutoff), .text(messageID == nil ? "" : logical)]
    if let replyTarget {
      let held = replyTarget.isAnnoyanceHeld ? "=1" : "!=1"
      scope = "AND m.thread!=? AND EXISTS(SELECT 1 FROM messages WHERE id=m.id AND (\(Self.annoyanceDispositionSQL))" + held + ")"
      bindings.append(.text(replyTarget.thread))
    }
    let history = try db.query("""
      SELECT m.id,t.stamp,m.subject,t.summary,s.sent,m.thread,\(replyTarget == nil ? "NULL" : "m.header")
      FROM profile_turns t INDEXED BY profileHistory
      CROSS JOIN profile_sources s ON s.id=(SELECT id FROM profile_sources WHERE account=t.account AND address=t.address
        AND logical=t.logical AND kind='person' ORDER BY complete DESC,id LIMIT 1) AND s.address=t.address
      JOIN messages m ON m.id=s.id WHERE t.account=? AND t.address=? AND t.stamp<? AND t.summary IS NOT NULL
        AND t.logical!=? \(scope) ORDER BY t.stamp DESC,t.logical LIMIT ?
      """, bindings + [.number(Int64(max(0,limit)))]) {
        ProfileInteraction(messageID: string($0, 0), date: Self.profileDate($0, 1), subject: string($0, 2),
                           summary: string($0, 3), thread: string($0, 5), sent: sqlite3_column_int($0, 4) != 0,
                           recipientHeader: sqlite3_column_type($0, 6) == SQLITE_NULL ? nil : bytes($0, 6))
      }
    return StoredContactProfile(participant: person, history: history, statistics: nil)
  }

  private static func profileDate(_ row: OpaquePointer, _ column: Int32) -> Date {
    Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(row, column)))
  }
}
