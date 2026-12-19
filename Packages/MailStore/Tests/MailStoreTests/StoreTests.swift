import Foundation
import Testing

@testable import MailStore

@Test func reconciliationSearchAndUndoIdentity() async throws {
  let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = try MessageStore(file: dir.appending(path: "mail.db"))
  let account = UUID()
  let loc = MailLocation(UUID(), "INBOX", 55, 17)
  let other = MailLocation(account, "INBOX", 55, 17)
  func insert(_ loc: MailLocation) async throws -> String {
    try await store.upsert(
      IndexedMessage(
        location: loc, timestamp: 123, sender: "sender", subject: "Termin", snippet: "",
        thread: "root", read: false, flagged: false, historical: true, complete: true,
        header: Data()),
      body: Data([1]), text: "Überweisung bestätigt")
  }
  let id = try await insert(loc)
  #expect(try await insert(loc) == id)
  let otherID = try await insert(other)
  #expect(otherID != id)
  #expect(try await store.page(filter: .all, search: "überweisung").count == 2)
  try await store.analyze(id, result: Data([2]), attention: false, review: false)
  #expect(try await store.page(filter: .attention).map(\.id) == [otherID])
  let moved = MailLocation(loc.account, "Rechnungen", 2, 3)
  try await store.relocate(id, from: loc, to: moved)
  #expect(try await store.message(id)?.location == moved)
  _ = try await store.reconcile(account: account, folder: "INBOX", validity: 56, uids: [17])
  #expect(try await store.body(otherID) == nil)
  #expect(try await store.page(filter: .all, search: "bestätigt").map(\.id) == [id])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DAYMAIL_SCALE_TEST"] == "1"))
func archiveAndDailyWorkload() async throws {
  let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = try MessageStore(file: dir.appending(path: "archive.sqlite"))
  let accounts = [UUID(), UUID(), UUID(), UUID()]
  let start = Date()
  for i in 0..<100200 {
    let marker = i == 99999 ? "Wanderausflug" : "Termin"
    let loc = MailLocation(accounts[i % 4], "INBOX", 1, UInt32(i / 4 + 1))
    let daily = i >= 100000
    let root = i - i % 40 + i % 4
    let header = try JSONSerialization.data(withJSONObject: [
      "messageID": "<m-\(i)@example.test>", "references": root == i ? [] : ["<m-\(root)@example.test>"]
    ] as [String: Any])
    let r = IndexedMessage(
      location: loc, timestamp: Int64(i), sender: "office@example.test", subject: marker,
      snippet: "", thread: "topic-\(i)", read: false, flagged: false, historical: !daily,
      complete: daily, header: header)
    try await store.upsert(
      r, body: daily ? Data([1]) : nil, text: daily ? "Synthetic meeting invitation" : "")
  }
  let queryStart = Date()
  let page = try await store.conversationPage(filter: .inbox, limit: 100)
  #expect(page.count == 100 && page.allSatisfy { $0.conversationCount == 10 })
  #expect(Set(page.map(\.thread)).count == 100 && page.first?.timestamp == 100199)
  print("Grouped inbox first page on 100,200 messages: \(Date().timeIntervalSince(queryStart))s")
  #expect(try await store.missingBodies(account: accounts[0], folder: "INBOX", since: 0,
                                        historical: true, limit: 3) == [25000, 24999, 24998])
  let results = try await store.page(filter: .all, search: "from:office Wanderausflug")
  #expect(results.count == 1)
  #expect(try await store.page(filter: .all, search: "invitation", limit: 201).count == 200)
  #expect(try await store.nextAnalysis()?.historical == false)
  let older = try await store.archiveCandidates(currentRevision: "new", limit: 32)
  #expect(older.count == 32 && older.allSatisfy { $0.historical && !$0.complete })
  let daily = try #require(try await store.nextAnalysis(historical: false))
  let assessed = Data(#"{"result":{"risk":"ordinary","source":"local","processingComplete":true}}"#.utf8)
  try await store.analyze(daily.id, result: assessed, attention: true, review: false, riskBand: .safe,
                          smartTags: [.important], revision: "new")
  #expect(try await store.page(filter: .tag(.important), search: "from:office invitation").map(\.id) == [daily.id])
  #expect(try await store.page(filter: .tag(.newsletter)).isEmpty)
  #expect(try await store.page(filter: .inbox, limit: 1, sort: .importantFirst).map(\.id) == [daily.id])
  #expect(try await store.page(filter: .accountInbox(accounts[0]), limit: 1, sort: .oldest).first?.timestamp == 0)
  print(
    "100,000 archive headers + 200 arrivals: \(Date().timeIntervalSince(start))s; search, tag, inbox sort and queue queries: \(Date().timeIntervalSince(queryStart))s"
  )
  let ruleStart = Date()
  let senderRule = try AnnoyanceRule(kind: .sender, value: "office@example.test")
  try await store.addAnnoyanceRule(senderRule)
  let afterRule = Date()
  // The incomplete legacy assessment lacks importance and cannot authorize a release.
  #expect(try await store.page(filter: .inbox).isEmpty)
  #expect(try await store.page(filter: .annoyance, search: "from:office Wanderausflug").count == 1)
  #expect(try await store.page(filter: .annoyance, limit: 1, offset: 100199).count == 1)
  #expect(try await store.page(filter: .annoyance, limit: 1, offset: 100200).isEmpty)
  try await store.removeAnnoyanceRule(senderRule.id)
  #expect(try await store.page(filter: .annoyance).isEmpty)
  #expect(try await store.page(filter: .inbox, search: "Wanderausflug").count == 1)
  print("100,200 matching messages: add sender in \(afterRule.timeIntervalSince(ruleStart))s; "
    + "check both mailboxes, search, last page and remove in \(Date().timeIntervalSince(afterRule))s.")
}

@Test func diagnosticJournalRetains48HoursAcrossWritersAndRestarts() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let now = Date(timeIntervalSince1970: 2_000_000_000)
  let cutoff = now.addingTimeInterval(-48 * 3600)
  let old = DiagnosticJournal(directory: directory, now: { cutoff.addingTimeInterval(-0.001) })
  old.record(source: "Mail worker", level: "Info", event: "Expired", detail: "")
  old.flush()
  let boundary = DiagnosticJournal(directory: directory, now: { cutoff })
  boundary.record(source: "Daymail", level: "Info", event: "Boundary", detail: "")
  boundary.flush()
  let app = DiagnosticJournal(directory: directory, now: { now })
  #expect(try await app.recent().map(\.event) == ["Boundary"])
  let worker = DiagnosticJournal(directory: directory, now: { now })
  for n in 1...20 {
    app.record(source: "Daymail", level: "Info", event: "Sync", detail: String(n))
    worker.record(source: "Mail worker", level: "Error", event: "Retry", detail: String(n))
  }
  app.flush()
  worker.flush()
  let restarted = DiagnosticJournal(directory: directory, now: { now })
  let rows = try await restarted.recent()
  #expect(rows.count == 41 && rows.last?.event == "Boundary")
  #expect(rows.prefix(40).map(\.id) == rows.prefix(40).map(\.id).sorted(by: >))
  #expect(try await restarted.recent(errorsOnly: true, limit: 3).map(\.detail) == ["20", "19", "18"])
  let later = DiagnosticJournal(directory: directory, now: { now.addingTimeInterval(48 * 3600 + 1) })
  later.record(source: "Daymail", level: "Info", event: "New session", detail: "")
  later.flush()
  // Reading with the old clock proves that the write physically pruned the expired rows.
  #expect(try await restarted.recent().map(\.event) == ["New session"])
}
