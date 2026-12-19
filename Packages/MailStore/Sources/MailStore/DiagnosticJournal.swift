import Foundation
import OSLog
import SQLite3

public struct DiagnosticEntry: Identifiable, Sendable {
  public let id: Int64
  public let date: Date
  public let level: String
  public let source: String
  public let event: String
  public let detail: String
}

/// The app and mail service can append independently, including while the mailbox is unavailable.
public final class DiagnosticJournal: @unchecked Sendable {
  private let directory: URL
  private let queue = DispatchQueue(label: "Daymail.DiagnosticJournal", qos: .utility)
  // Only the serial queue accesses the connection. SQLite coordinates separate processes.
  private var connection: Database?
  private let now: @Sendable () -> Date

  public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
    self.directory = directory.appending(path: "Diagnostics", directoryHint: .isDirectory)
    self.now = now
  }

  private func database() throws -> Database {
    if let connection { return connection }
    try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let db = try Database(directory.appending(path: "activity.sqlite"))
    try db.execute("""
      PRAGMA secure_delete = ON;
      CREATE TABLE IF NOT EXISTS events (
        id INTEGER PRIMARY KEY, time INTEGER NOT NULL, level TEXT NOT NULL, source TEXT NOT NULL,
        event TEXT NOT NULL, detail TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS events_time ON events(time);
      """)
    connection = db
    return db
  }

  private func prune(_ db: Database) throws {
    let cutoff = Int64(now().addingTimeInterval(-48 * 3600).timeIntervalSince1970 * 1000)
    try db.run("DELETE FROM events WHERE time < ?", [.number(cutoff)])
  }

  public func record(source: String, level: String, event: String, detail: String) {
    let time = Int64(now().timeIntervalSince1970 * 1000)
    queue.async {
      do {
        let db = try self.database()
        try db.transaction {
          try db.run("INSERT INTO events(time,level,source,event,detail) VALUES (?,?,?,?,?)",
                     [.number(time), .text(level), .text(source), .text(event), .text(detail)])
          try self.prune(db)
        }
      } catch {
        Logger(subsystem: "Daymail", category: "Diagnostics").error("Could not write the local diagnostic log.")
      }
    }
  }

  /// Drain writes before the helper exits or hands the store back to the main app.
  public func flush() { queue.sync {} }

  public func recent(errorsOnly: Bool = false, limit: Int? = nil) async throws -> [DiagnosticEntry] {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        continuation.resume(with: Result {
          let db = try self.database()
          try self.prune(db)
          let filter = errorsOnly ? "WHERE level='Error'" : ""
          let sql = "SELECT id,time,level,source,event,detail FROM events \(filter) ORDER BY time DESC,id DESC LIMIT ?"
          return try db.query(sql, [.number(limit.map { Int64(max(0, $0)) } ?? -1)]) { row in
            DiagnosticEntry(id: sqlite3_column_int64(row, 0),
                            date: Date(timeIntervalSince1970: sqlite3_column_double(row, 1) / 1000),
                            level: string(row, 2), source: string(row, 3), event: string(row, 4), detail: string(row, 5))
          }
        })
      }
    }
  }
}
