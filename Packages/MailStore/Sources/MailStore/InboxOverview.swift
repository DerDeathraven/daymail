import Foundation
import SQLite3

/// One assessed group before account folders and saved rule conditions are resolved.
public struct FilingCandidate: Sendable {
  public let account, sender, subject, category, exampleID: String
  public let count: Int
}

extension MessageStore {
  public func unreadInboxCounts(on day: DateInterval) throws -> [String: Int] {
    guard let query = try listCriteria(filter: .unreadInbox(account: nil, day: day), risk: nil) else { return [:] }
    let rows = try db.query("""
      SELECT account, COUNT(DISTINCT coalesce('wire:' || wire_id,'local:' || id))
      FROM (SELECT *,\(query.hasRules ? Self.annoyanceDispositionSQL : "0") AS annoyance_disposition FROM messages)
      WHERE \(query.clause) GROUP BY account
      """, query.bind) { (string($0, 0), Int(sqlite3_column_int64($0, 1))) }
    return Dictionary(uniqueKeysWithValues: rows)
  }

  public func filingCandidates(account: String?) throws -> [FilingCandidate] {
    guard var query = try listCriteria(filter: .inbox, risk: nil) else { return [] }
    if let account {
      query.clause += " AND account=?"
      query.bind.append(.text(account))
    }
    return try db.query("""
      WITH assessed AS (
        SELECT account,sender,subject,id,stamp,wire_id,\(query.hasRules ? Self.annoyanceDispositionSQL : "0") AS annoyance_disposition,
          CASE WHEN json_valid(CAST(analysis AS TEXT)) THEN
            CASE WHEN json_extract(CAST(analysis AS TEXT),'$.result.source') IN ('local','cloud','codex')
              THEN json_extract(CAST(analysis AS TEXT),'$.result.category') END
          END AS category
        FROM messages WHERE (\(query.clause)) AND analysis IS NOT NULL AND subject!=''
      ), ranked AS (
        SELECT *,ROW_NUMBER() OVER (PARTITION BY account,sender,subject,category ORDER BY stamp DESC,id) AS position
        FROM assessed WHERE category IS NOT NULL AND category NOT IN ('','Review')
      )
      SELECT account,sender,subject,category,MAX(CASE WHEN position=1 THEN id END),
        COUNT(DISTINCT coalesce('wire:' || wire_id,'local:' || id))
      FROM ranked GROUP BY account,sender,subject,category ORDER BY MAX(stamp) DESC,5
      """, query.bind) { row in
      FilingCandidate(account: string(row, 0), sender: string(row, 1), subject: string(row, 2),
                      category: string(row, 3), exampleID: string(row, 4), count: Int(sqlite3_column_int64(row, 5)))
    }
  }
}
