import Foundation
import SQLite3

public struct StoreError: Error, LocalizedError, Sendable {
  public let message: String
  public var errorDescription: String? { message }
  public init(_ message: String) { self.message = message }
}

enum Cell {
  case text(String)
  case number(Int64)
  case bytes(Data)
  case null
}

// Every operation on a connection runs synchronously inside MessageStore's actor.
final class Database {
  let handle: OpaquePointer
  static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  init(_ url: URL) throws {
    var connection: OpaquePointer?
    let status = sqlite3_open_v2(
      url.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil
    )
    guard status == SQLITE_OK, let connection else {
      if let connection { sqlite3_close(connection) }
      throw StoreError("The mail database could not be opened.")
    }
    handle = connection
    sqlite3_busy_timeout(handle, 5000)
  }
  deinit { sqlite3_close(handle) }

  func execute(_ sql: String) throws {
    guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
  }

  func transaction<T>(readOnly: Bool = false, _ block: () throws -> T) throws -> T {
    try execute(readOnly ? "BEGIN DEFERRED" : "BEGIN IMMEDIATE")
    do {
      let value = try block()
      try execute("COMMIT")
      return value
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  func query<T>(_ sql: String, _ values: [Cell], map: (OpaquePointer) throws -> T) throws -> [T] {
    var rows: [T] = []
    try scan(sql, values) { statement in
      rows.append(try map(statement))
      return true
    }
    return rows
  }

  /// Finalize the statement as soon as the caller has collected a page.
  func scan(_ sql: String, _ values: [Cell], while consume: (OpaquePointer) throws -> Bool) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw failure()
    }
    defer { sqlite3_finalize(statement) }
    for (index, cell) in values.enumerated() {
      let i = Int32(index + 1)
      let status: Int32
      switch cell {
      case .text(let s):
        status = sqlite3_bind_text(statement, i, s, Int32(s.utf8.count), Self.transient)
      case .number(let n): status = sqlite3_bind_int64(statement, i, n)
      case .bytes(let data):
        status =
          data.isEmpty
          ? sqlite3_bind_zeroblob(statement, i, 0)
          : data.withUnsafeBytes {
            sqlite3_bind_blob64(statement, i, $0.baseAddress, UInt64($0.count), Self.transient)
          }
      case .null: status = sqlite3_bind_null(statement, i)
      }
      guard status == SQLITE_OK else { throw failure() }
    }
    while true {
      switch sqlite3_step(statement) {
      case SQLITE_ROW: if try !consume(statement) { return }
      case SQLITE_DONE: return
      default: throw failure()
      }
    }
  }

  func run(_ sql: String, _ values: [Cell] = []) throws {
    _ = try query(sql, values) { _ in () }
  }
  private func failure() -> StoreError { StoreError(String(cString: sqlite3_errmsg(handle))) }
}

func string(_ row: OpaquePointer, _ index: Int32) -> String {
  guard let ptr = sqlite3_column_text(row, index) else { return "" }
  return String(
    decoding: UnsafeBufferPointer(start: ptr, count: Int(sqlite3_column_bytes(row, index))),
    as: UTF8.self)
}
func bytes(_ row: OpaquePointer, _ index: Int32) -> Data {
  guard let ptr = sqlite3_column_blob(row, index) else { return Data() }
  return Data(bytes: ptr, count: Int(sqlite3_column_bytes(row, index)))
}
