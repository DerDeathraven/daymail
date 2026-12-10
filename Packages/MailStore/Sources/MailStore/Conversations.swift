import Foundation
import SQLite3

/// One complete provider search result, scoped to a mailbox generation.
public struct MailFolderMatch: Sendable, Encodable {
  public let account: UUID
  public let folder: String
  public let matching: MailUIDMatch

  public init(account: UUID, folder: String, matching: MailUIDMatch) {
    self.account = account
    self.folder = folder
    self.matching = matching
  }
}

private struct ThreadHeaders: Decodable {
  var messageID: String?
  var references: [String]?
}

extension MessageStore {
  static func migrateConversations(_ database: Database) throws {
    let columns = try database.query("PRAGMA table_info(messages)", []) { string($0, 1) }
    if !columns.contains("wire_id") {
      try database.execute("""
        ALTER TABLE messages ADD COLUMN wire_id TEXT;
        ALTER TABLE messages ADD COLUMN conversation_sent INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE messages ADD COLUMN conversation_draft INTEGER NOT NULL DEFAULT 0;
        UPDATE messages SET thread='local:'||id WHERE thread LIKE 'wire:%';
        """)
    }
    if !columns.contains("conversation_draft_flag") {
      try database.execute("ALTER TABLE messages ADD COLUMN conversation_draft_flag INTEGER NOT NULL DEFAULT 0")
    }
    if !columns.contains("conversation_local_parent") {
      try database.execute("ALTER TABLE messages ADD COLUMN conversation_local_parent TEXT")
    }
    // SQLite permits index hints in the subquery of a trigger. The outer delete then
    // seeks the token primary keys, even before an archive has planner statistics.
    let pruneTokens = """
      DELETE FROM conversation_tokens WHERE (account,token) IN (
        SELECT account,token FROM conversation_tokens INDEXED BY conversationTokenThread
        WHERE account=old.account AND thread=old.thread);
      """
    try database.execute("""
      CREATE TABLE IF NOT EXISTS conversation_tokens(
        account TEXT NOT NULL, token TEXT NOT NULL, thread TEXT NOT NULL, sent INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY(account,token)) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS conversationTokenThread ON conversation_tokens(account,thread);
      CREATE TABLE IF NOT EXISTS conversation_folder_roles(
        account TEXT NOT NULL, folder TEXT NOT NULL, sent INTEGER NOT NULL, draft INTEGER NOT NULL,
        PRIMARY KEY(account,folder)) WITHOUT ROWID;
      CREATE TRIGGER IF NOT EXISTS removeConversationTokens AFTER DELETE ON messages
      WHEN old.thread LIKE 'wire:%' AND NOT EXISTS (SELECT 1 FROM messages WHERE account=old.account AND thread=old.thread)
      BEGIN \(pruneTokens) END;
      CREATE TRIGGER IF NOT EXISTS moveConversationTokens AFTER UPDATE OF account,thread ON messages
      WHEN old.thread LIKE 'wire:%' AND (old.account!=new.account OR old.thread!=new.thread)
        AND NOT EXISTS (SELECT 1 FROM messages WHERE account=old.account AND thread=old.thread)
      BEGIN \(pruneTokens) END;
      CREATE TABLE IF NOT EXISTS conversation_migration(cursor INTEGER NOT NULL);
      INSERT INTO conversation_migration SELECT 0 WHERE NOT EXISTS (SELECT 1 FROM conversation_migration);
      PRAGMA user_version=6;
      """)
    // Read the same durable folder roles/overrides as the bridge before considering older
    // reply headers. An unsent draft may refer to a real conversation.
    let savedRoles = try database.query("SELECT value FROM documents WHERE bucket='roles' AND key='all'", []) {
      try? JSONDecoder().decode([String: [String: String]].self, from: bytes($0, 0))
    }.first ?? nil
    struct AccountFolders: Decodable {
      struct Settings: Decodable { let sentFolder, draftsFolder: String? }
      let settings: Settings
    }
    let overrides = try database.query("SELECT key,value FROM documents WHERE bucket='account'", []) { row in
      try? (string(row, 0), JSONDecoder().decode(AccountFolders.self, from: bytes(row, 1)).settings)
    }
    let settings = Dictionary(uniqueKeysWithValues: overrides.compactMap { $0 })
    let folders = try database.query("SELECT DISTINCT account,folder FROM messages", []) {
      (string($0, 0), string($0, 1))
    }
    for (account, folder) in folders {
      let override = settings[account]
      let role: String
      if override?.draftsFolder == folder { role = "drafts" }
      else if override?.sentFolder == folder { role = "sent" }
      else { role = savedRoles?[account]?[folder] ?? folder.lowercased() }
      try database.run("""
        INSERT OR REPLACE INTO conversation_folder_roles(account,folder,sent,draft) VALUES(?,?,?,?)
        """, [.text(account), .text(folder), .number(role == "sent" ? 1 : 0),
              .number(["drafts", "outbox"].contains(role) ? 1 : 0)])
    }
  }

  /// Persist the cursor in the same commit as membership updates. A restart can continue
  /// from the last successful batch with the original IDs, assessments and bodies intact.
  static func resumeConversationMigration(_ database: Database) throws {
    var more = true
    while more {
      more = try database.transaction {
        let next = try database.query("SELECT cursor FROM conversation_migration", []) {
          sqlite3_column_int64($0, 0)
        }.first
        guard let cursor = next else { return false }
        let rows = try database.query("""
          SELECT m.rowid,m.id,m.account,m.header,MAX(m.conversation_sent,coalesce(r.sent,0)),
                 coalesce(r.draft,m.conversation_draft) OR m.conversation_draft_flag
          FROM messages m LEFT JOIN conversation_folder_roles r ON r.account=m.account AND r.folder=m.folder
          WHERE m.rowid>? ORDER BY m.rowid LIMIT 500
          """, [.number(cursor)]) { row in
            (sqlite3_column_int64(row, 0), string(row, 1), string(row, 2), bytes(row, 3),
             sqlite3_column_int(row, 4) != 0, sqlite3_column_int(row, 5) != 0)
          }
        guard let last = rows.last else {
          try database.execute("DELETE FROM conversation_migration")
          return false
        }
        for (_, id, account, header, sent, draft) in rows {
          try indexConversation(database, id: id, account: account, header: header, sent: sent, draft: draft,
                                parent: nil)
        }
        try database.run("UPDATE conversation_migration SET cursor=?", [.number(last.0)])
        return true
      }
    }
  }

  /// Message-ID local parts are opaque. Brackets, surrounding whitespace and domain case can
  /// differ between the native Mail envelope and parsed wire headers.
  private static func normalizedID(_ value: String) -> String? {
    var id = value.trimmingCharacters(in: .whitespacesAndNewlines)[...]
    if id.first == "<", id.last == ">" { id = id.dropFirst().dropLast() }
    guard !id.isEmpty, id.utf8.count <= 998, let at = id.lastIndex(of: "@"), at != id.startIndex,
          id.index(after: at) != id.endIndex,
          !id.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }),
          !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
    return String(id[..<at]) + id[at...].lowercased()
  }

  // A sparse refresh can add reply links without carrying recipients or the richer body header.
  static func mergingThreadHeaders(_ base: Data, with other: Data) -> Data {
    guard let extra = try? JSONDecoder().decode(ThreadHeaders.self, from: other) else { return base }
    guard (try? JSONDecoder().decode(ThreadHeaders.self, from: base)) != nil else { return other }
    return mergingThreadHeaders(base, messageID: extra.messageID, references: extra.references ?? [])
  }

  private static func mergingThreadHeaders(_ base: Data, messageID: String?, references: [String]) -> Data {
    guard !references.isEmpty || messageID != nil,
          var fields = (try? JSONSerialization.jsonObject(with: base)) as? [String: Any] else { return base }
    var changed = false
    if fields["messageID"] as? String == nil, let messageID, normalizedID(messageID) != nil {
      fields["messageID"] = messageID
      changed = true
    }
    let original = fields["references"] as? [String] ?? []
    var known = Set(original.compactMap(normalizedID))
    let additions = references.filter {
      guard let token = normalizedID($0) else { return false }
      return known.insert(token).inserted
    }
    if !additions.isEmpty {
      fields["references"] = original + additions
      changed = true
    }
    return changed ? (try? JSONSerialization.data(withJSONObject: fields)) ?? base : base
  }

  static func indexConversation(_ database: Database, id: String, account: String, header: Data,
                                sent: Bool, draft: Bool, parent: String?) throws {
    let headers = try? JSONDecoder().decode(ThreadHeaders.self, from: header)
    let wire = headers?.messageID.flatMap(normalizedID)
    let localThread = "local:" + id
    if draft {
      let prior = try database.query("""
        SELECT thread FROM messages WHERE id=? AND conversation_draft=0 AND thread LIKE 'wire:%'
        """, [.text(id)]) { string($0, 0) }.first
      try database.run("UPDATE messages SET thread=?,wire_id=?,conversation_draft=1 WHERE id=?",
                       [.text(localThread), wire.map(Cell.text) ?? .null, .text(id)])
      if let prior { try rebuildConversation(database, account: account, thread: prior) }
      return
    }
    let references = (headers?.references ?? []) + [parent].compactMap { $0 }
    var tokens = references.compactMap(normalizedID)
    if let wire { tokens.append(wire) }
    var seen = Set<String>()
    tokens = tokens.filter { seen.insert($0).inserted }
    if tokens.isEmpty {
      // A repeated sparse header cannot undo previously discovered membership.
      try database.run("""
        UPDATE messages SET thread=CASE WHEN thread LIKE 'wire:%' THEN thread ELSE ? END,
          conversation_sent=MAX(conversation_sent,?),conversation_draft=0 WHERE id=?
        """, [.text(localThread), .number(sent ? 1 : 0), .text(id)])
      return
    }

    let encoded = String(decoding: try JSONEncoder().encode(tokens), as: UTF8.self)
    // Drive this join from the small list of references. Grouping by thread first can
    // make SQLite scan every token in the account for each incoming message.
    let groups = try database.query("""
      SELECT DISTINCT t.thread FROM json_each(?) keys CROSS JOIN conversation_tokens t
      ON t.account=? AND t.token=keys.value ORDER BY t.thread
      """, [.text(encoded), .text(account)]) { string($0, 0) }
    // A row lacking a wire ID can still connect two sets as richer references arrive.
    let previous = try database.query("SELECT thread FROM messages WHERE id=? AND thread LIKE 'wire:%'",
                                      [.text(id)]) { string($0, 0) }.first
    let group = groups.first ?? previous ?? "wire:" + tokens[0]
    for other in Set(groups + [previous].compactMap { $0 }).subtracting([group]) {
      let bind: [Cell] = [.text(group), .text(account), .text(other)]
      try database.run("UPDATE conversation_tokens INDEXED BY conversationTokenThread SET thread=? WHERE account=? AND thread=?", bind)
      try database.run("UPDATE messages SET thread=? WHERE account=? AND thread=?", bind)
    }
    try database.run("""
      INSERT OR IGNORE INTO conversation_tokens(account,token,thread)
      SELECT ?,value,? FROM json_each(?)
      """, [.text(account), .text(group), .text(encoded)])
    if sent, let wire {
      try database.run("UPDATE conversation_tokens SET sent=1 WHERE account=? AND token=? AND sent=0",
                       [.text(account), .text(wire)])
    }
    try database.run("""
      UPDATE messages SET thread=?,wire_id=coalesce(?,wire_id),conversation_sent=MAX(conversation_sent,?),
        conversation_draft=0,conversation_local_parent=coalesce(?,conversation_local_parent) WHERE id=?
      """, [.text(group), wire.map(Cell.text) ?? .null, .number(sent ? 1 : 0),
            parent.flatMap(normalizedID).map(Cell.text) ?? .null, .text(id)])
  }

  // Late provider flags or corrected folder roles can withdraw a draft that previously
  // connected two branches. Rebuild only that component from its remaining evidence.
  private static func rebuildConversation(_ database: Database, account: String, thread: String) throws {
    let group: [Cell] = [.text(account), .text(thread)]
    let rows = try database.query("""
      SELECT id,header,\(sentEvidenceSQL),conversation_local_parent FROM messages
      WHERE account=? AND thread=? AND conversation_draft=0 ORDER BY stamp,id
      """, group) { row in
        (string(row, 0), bytes(row, 1), sqlite3_column_int(row, 2) != 0,
         sqlite3_column_type(row, 3) == SQLITE_NULL ? nil : string(row, 3))
      }
    guard !rows.isEmpty else { return }
    // The trigger releases the old token map when the last row leaves the component.
    try database.run("UPDATE messages SET thread='local:'||id WHERE account=? AND thread=?", group)
    for (id, header, sent, parent) in rows {
      try indexConversation(database, id: id, account: account, header: header, sent: sent, draft: false, parent: parent)
    }
  }

  public func enrichConversationHeaders(_ id: String, at location: MailLocation, references: [String],
                                        draftFlag: Bool?) throws {
    guard !references.isEmpty || draftFlag != nil else { return }
    try db.transaction {
      guard let record = try byLocation(location), record.id == id else { return }
      let data = Self.mergingThreadHeaders(record.header, messageID: nil, references: references)
      let flag = draftFlag ?? record.conversationDraftFlag ?? false
      let flagChanged = flag != (record.conversationDraftFlag ?? false)
      guard flagChanged || data != record.header else { return }
      let role = try conversationRole(location)
      try Self.indexConversation(db, id: id, account: location.account.uuidString, header: data,
                                 sent: role.sent || record.isConversationSent, draft: role.draft || flag,
                                 parent: record.localReplyParentID)
      try db.run("UPDATE messages SET header=?,conversation_draft_flag=? WHERE id=?",
                 [.bytes(data), .number(flag ? 1 : 0), .text(id)])
    }
  }

  public func setConversationFolderRole(account: UUID, folder: String, sent: Bool, draft: Bool) throws {
    let scope: [Cell] = [.text(account.uuidString), .text(folder)]
    try db.transaction {
      try db.run("""
        INSERT INTO conversation_folder_roles(account,folder,sent,draft) VALUES(?,?,?,?)
        ON CONFLICT(account,folder) DO UPDATE SET sent=excluded.sent,draft=excluded.draft
        WHERE sent!=excluded.sent OR draft!=excluded.draft
        """, scope + [.number(sent ? 1 : 0), .number(draft ? 1 : 0)])
      if sent {
        try db.run("""
          UPDATE conversation_tokens SET sent=1 WHERE account=? AND sent=0 AND token IN (
            SELECT wire_id FROM messages WHERE account=? AND folder=? AND wire_id IS NOT NULL AND conversation_sent=0)
          """, [.text(account.uuidString)] + scope)
        try db.run("UPDATE messages SET conversation_sent=1 WHERE account=? AND folder=? AND conversation_sent=0", scope)
      }
      if draft {
        let groups = try db.query("""
          SELECT DISTINCT thread FROM messages WHERE account=? AND folder=? AND conversation_draft=0
            AND thread LIKE 'wire:%'
          """, scope) { string($0, 0) }
        try db.run("""
          UPDATE messages SET conversation_draft=1,thread='local:'||id
          WHERE account=? AND folder=? AND conversation_draft=0
          """, scope)
        for group in groups { try Self.rebuildConversation(db, account: account.uuidString, thread: group) }
        return
      }
      let altered = try db.query("""
        SELECT id,header,conversation_sent,conversation_draft_flag,conversation_local_parent FROM messages
        WHERE account=? AND folder=? AND conversation_draft!=(? OR conversation_draft_flag)
        """, scope + [.number(draft ? 1 : 0)]) {
          (string($0, 0), bytes($0, 1), sqlite3_column_int($0, 2) != 0, sqlite3_column_int($0, 3) != 0,
           sqlite3_column_type($0, 4) == SQLITE_NULL ? nil : string($0, 4))
        }
      for (id, header, priorSent, flag, parent) in altered {
        try Self.indexConversation(db, id: id, account: account.uuidString, header: header,
                                   sent: sent || priorSent, draft: draft || flag, parent: parent)
      }
    }
  }

  private func conversationRole(_ location: MailLocation) throws -> (sent: Bool, draft: Bool) {
    let roles = try db.query("SELECT sent,draft FROM conversation_folder_roles WHERE account=? AND folder=?",
                             [.text(location.account.uuidString), .text(location.folder)]) {
      (sqlite3_column_int($0, 0) != 0, sqlite3_column_int($0, 1) != 0)
    }.first
    let name = location.folder.lowercased()
    return roles ?? (name == "sent", ["drafts", "outbox"].contains(name))
  }

  func updateMovedConversation(_ id: String, from: MailLocation, to: MailLocation) throws {
    let role = try conversationRole(to)
    if from.account != to.account {
      try db.run("UPDATE messages SET thread=?,conversation_sent=0,conversation_local_parent=NULL WHERE id=?",
                 [.text("local:" + id), .text(id)])
    }
    guard let row = try message(id) else { return }
    let draft = role.draft || row.conversationDraftFlag == true
    guard row.isConversationDraft != draft || from.account != to.account || role.sent else { return }
    try Self.indexConversation(db, id: id, account: to.account.uuidString, header: row.header,
                               sent: row.isConversationSent || role.sent, draft: draft, parent: row.localReplyParentID)
  }

  static let sentEvidenceSQL = """
    conversation_sent OR EXISTS(SELECT 1 FROM conversation_tokens t
      WHERE t.account=messages.account AND t.token=messages.wire_id AND t.sent=1)
    """

  public func conversationMembers(_ anchor: IndexedMessage) throws -> [IndexedMessage] {
    guard let current = try message(anchor.id), current.location.account == anchor.location.account else { return [] }
    if current.isConversationDraft { return [current] }
    let held = current.isAnnoyanceHeld ? "=1" : "!=1"
    let records = try select("account=? AND thread=? AND conversation_draft=0 AND annoyance_disposition" + held,
                             [.text(current.location.account.uuidString), .text(current.thread)],
                             order: "stamp ASC,id", limit: .max)
    // Prefer the physical copy the user opened. Keep a deterministic representative for each
    // other wire message, retaining operations on concrete folder locations.
    var positions = [String: Int]()
    var history = [IndexedMessage]()
    for row in records {
      let key = row.wireID.map { "wire:" + $0 } ?? "local:" + row.id
      if let position = positions[key] {
        if row.id == anchor.id { history[position] = row }
      } else {
        positions[key] = history.count
        history.append(row)
      }
    }
    let count = history.count
    for index in history.indices { history[index].conversationCount = count }
    return history
  }

  public func conversationPage(filter: MailFilter, search: String = "", limit: Int = 100, offset: Int = 0,
                               risk: RiskBand? = nil, sort: MailListOrder = .newest,
                               serverMatches: [MailFolderMatch] = []) throws -> [IndexedMessage] {
    try db.transaction(readOnly: true) {
      guard limit > 0, let query = try listCriteria(filter: filter, risk: risk) else { return [] }
      var text = Self.searchCriteria(search)
      if !serverMatches.isEmpty {
        let json = String(decoding: try JSONEncoder().encode(serverMatches), as: UTF8.self)
        // Drive the unique mailbox-location lookup from each provider UID. Reordering
        // this join can walk the entire UID array again for every message in a folder.
        text.clause = """
          ((\(text.clause)) OR rowid IN (
            WITH boxes AS MATERIALIZED (
              SELECT json_extract(value,'$.account') AS account,json_extract(value,'$.folder') AS folder,
                json_extract(value,'$.matching.validity') AS validity,json_extract(value,'$.matching.uids') AS uids
              FROM json_each(?)
            ) SELECT m.rowid FROM boxes CROSS JOIN json_each(boxes.uids) hit CROSS JOIN messages m
              ON m.account=boxes.account AND m.folder=boxes.folder AND m.validity=boxes.validity AND m.uid=hit.value))
          """
        text.bind.append(.text(json))
      }
      let disposition = query.hasRules ? Self.annoyanceDispositionSQL : "0"
      func eligible(using source: String) -> String {
        """
        SELECT id,stamp,account,thread,attention,review,risk_band,risk_policy_version,complete,
          analysis IS NOT NULL AS assessed,pending,\(disposition) AS annoyance_disposition
        FROM \(source) WHERE (\(query.clause)) AND (\(text.clause))
        """
      }
      let priority = Self.prioritySQL(assessed: "assessed")
      var bind = query.bind + text.bind
      let page: String, pageOrder: String, groupPriority: String
      if sort == .newest {
        // The first eligible physical copy in chronological order is the group's representative.
        // Stop reading candidates after the requested number of distinct groups, even with ties.
        struct Group: Hashable { let account: Data, thread: Data }
        var seen = Set<Group>()
        var ids: [String] = []
        try db.scan("WITH eligible AS (\(eligible(using: "messages"))) SELECT id,account,thread FROM eligible ORDER BY stamp DESC,id", bind) { row in
          // Keep SQLite BINARY equality for wire IDs, including canonically distinct Unicode spellings.
          if seen.insert(Group(account: bytes(row, 1), thread: bytes(row, 2))).inserted, seen.count > offset {
            ids.append(string(row, 0))
          }
          return ids.count < limit
        }
        guard !ids.isEmpty else { return [] }
        page = "SELECT value AS page_id, key AS page_position FROM json_each(?)"
        pageOrder = "page_position"
        groupPriority = """
          (SELECT MAX(\(priority)) FROM eligible
           WHERE eligible.account=messages.account AND eligible.thread=messages.thread)
          """
        bind.append(.text(String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)))
      } else {
        // Oldest sorts the newest matching representative. Important First promotes the
        // whole group when any matching member is important, so both need all matches.
        pageOrder = sort == .oldest ? "page_stamp ASC,page_id" : "page_priority DESC,page_stamp DESC,page_id"
        page = """
          SELECT page_id,page_stamp,page_priority FROM (
            SELECT id AS page_id,stamp AS page_stamp,ROW_NUMBER() OVER conversation AS position,
              MAX(\(priority)) OVER conversation AS page_priority FROM eligible
            WINDOW conversation AS (PARTITION BY account,thread ORDER BY stamp DESC,id
              ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
          ) WHERE position=1 ORDER BY \(pageOrder) LIMIT ? OFFSET ?
          """
        groupPriority = "page_priority"
        bind += [.number(Int64(limit)), .number(Int64(max(0, offset)))]
      }
      let visibility: String
      if !query.hasRules { visibility = "" }
      else if case .annoyance = filter { visibility = " AND member.disposition=1" }
      else { visibility = " AND member.disposition!=1" }
      // Count visible logical copies across folders, independently of the page's search and risk filters.
      // Drive the expensive row projection and counts from the small page of representative IDs.
      // When looking up a page's priority, seek its thread even if another index also matches
      // the filter. Without statistics SQLite can otherwise rescan the folder for each row.
      let source = sort == .newest ? "messages INDEXED BY byThread" : "messages"
      return try db.query("""
        WITH eligible AS NOT MATERIALIZED (\(eligible(using: source))), page AS MATERIALIZED (\(page)),
          members AS NOT MATERIALIZED (
            SELECT id,account,thread,wire_id,conversation_draft,\(disposition) AS disposition FROM messages
          )
        SELECT \(Self.messageColumns),\(groupPriority),
          CASE WHEN conversation_draft=1 THEN 1 ELSE (
            SELECT COUNT(DISTINCT coalesce('wire:'||member.wire_id,'local:'||member.id)) FROM members AS member
            WHERE member.account=messages.account AND member.thread=messages.thread AND member.conversation_draft=0\(visibility)
          ) END
        FROM page CROSS JOIN messages ON messages.id=page.page_id ORDER BY \(pageOrder)
        """, bind) { statement in
          var row = try Self.decodeMessage(statement)
          let countColumn = sqlite3_column_count(statement) - 1
          row.conversationPriority = sqlite3_column_int(statement, countColumn - 1) != 0
          row.conversationCount = Int(sqlite3_column_int64(statement, countColumn))
          return row
        }
    }
  }
}
