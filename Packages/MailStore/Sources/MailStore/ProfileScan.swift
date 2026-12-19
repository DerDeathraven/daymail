import Foundation
import SQLite3

/// A short-lived cursor over this account's text index. Never fetch MIME blobs or hydrate mail.
public struct ProfileScan: Sendable {
  fileprivate let account: UUID
  fileprivate let since, through, ceiling: Int64
  fileprivate let sent: Bool
  public let count: Int

  fileprivate var bounds: [Cell] {
    [.text(account.uuidString), .number(since), .number(through)]
  }
  fileprivate var predicate: String {
    let source = sent ? "conversation_sent=1" : "archive_excluded=0 AND conversation_sent=0"
    return "account=? AND stamp BETWEEN ? AND ? AND conversation_draft=0 AND (\(MessageStore.annoyanceDispositionSQL))!=1 AND " + source
  }
}

public struct ProfileRow: Sendable {
  public let cursor: Int64
  public let folder, sender, subject, text: String
  public let complete: Bool
}

extension MessageStore {
  public func profileScan(account: UUID, since: Date, through: Date, sent: Bool) throws -> ProfileScan {
    let range = ProfileScan(account: account, since: Int64(since.timeIntervalSince1970),
                            through: Int64(through.timeIntervalSince1970), ceiling: 0, sent: sent, count: 0)
    return try db.query("SELECT COUNT(*), MAX(rowid) FROM messages WHERE " + range.predicate, range.bounds) {
      ProfileScan(account: account, since: range.since, through: range.through,
                  ceiling: sqlite3_column_int64($0, 1), sent: sent, count: Int(sqlite3_column_int64($0, 0)))
    }[0]
  }

  public func profilePage(_ scan: ProfileScan, before: Int64?) throws -> [ProfileRow] {
    // Use direct Sent evidence only. A matching Message-ID on a received copy is insufficient.
    let metadata = scan.sent ? "sender,substr(subject,1,160)" : "'',''"
    return try db.query("""
      SELECT rowid,folder,\(metadata),complete,
        CASE WHEN complete=1 THEN (SELECT substr(body,1,2401) FROM search
          WHERE search.rowid=messages.rowid AND search.id=messages.id) END
      FROM messages WHERE \(scan.predicate) AND rowid<=? ORDER BY rowid DESC LIMIT 64
      """, scan.bounds + [.number(before.map { $0 - 1 } ?? scan.ceiling)]) { row in
      ProfileRow(cursor: sqlite3_column_int64(row, 0), folder: string(row, 1), sender: string(row, 2),
                 subject: string(row, 3), text: string(row, 5), complete: sqlite3_column_int(row, 4) != 0)
    }
  }
}
