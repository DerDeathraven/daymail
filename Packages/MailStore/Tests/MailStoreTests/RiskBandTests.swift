import Foundation
import Testing

@testable import MailStore

private func temporaryDatabase() throws -> URL {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  return directory.appending(path: "mail.sqlite")
}

private let legacyOrdinary = Data(#"{"risk":"ordinary"}"#.utf8)
private let legacySpam = Data(#"{"risk":"spam"}"#.utf8)
private let legacyUnknown = Data(#"{"risk":"unknown"}"#.utf8)

private func createVersionOneMailbox(_ url: URL, account: UUID) throws {
  let database = try Database(url)
  try database.execute(MessageStore.versionOneSchema)
  try database.execute("PRAGMA user_version=1")
  let fixtures: [(String, Data?, Bool, Bool)] = [
    ("impersonation", legacyOrdinary, true, false), ("promotion", legacySpam, true, false),
    ("unknown", legacyUnknown, true, false), ("waiting", nil, true, true),
    ("header", nil, false, false),
  ]
  for (index, fixture) in fixtures.enumerated() {
    let (id, analysis, complete, pending) = fixture
    try database.run(
      """
      INSERT INTO messages(id,account,folder,validity,uid,stamp,sender,subject,snippet,thread,seen,flagged,
        historical,complete,header,analysis,attention,review,pending)
      VALUES(?,?,'INBOX',42,?,?,'sender@example.test','receipt','','thread',0,1,1,?,x'77',?,1,0,?)
      """,
      [.text(id), .text(account.uuidString), .number(Int64(index + 1)), .number(Int64(index)),
       .number(complete ? 1 : 0), analysis.map(Cell.bytes) ?? .null, .number(pending ? 1 : 0)])
    if complete {
      try database.run("INSERT INTO bodies VALUES(?,x'88')", [.text(id)])
    }
    try database.run(
      "INSERT INTO search(rowid,id,sender,subject,body) SELECT rowid,id,sender,subject,'Synthetic' FROM messages WHERE id=?",
      [.text(id)])
  }
  try database.run("INSERT INTO documents VALUES('rules','one',?)", [.bytes(try JSONEncoder().encode("untouched"))])
}

@Test func upgradePreservesMailAndBackfillsWithCrashSafeProgress() async throws {
  let url = try temporaryDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let account = UUID()
  try createVersionOneMailbox(url, account: account)
  let store = try MessageStore(file: url)
  #expect(try await store.page(filter: .risk(.safe)).isEmpty)
  #expect(try await store.page(filter: .all).count == 5)
  #expect(try await store.body("impersonation") == Data([0x88]))
  #expect(try await store.value(String.self, bucket: "rules", key: "one") == "untouched")
  #expect(try await store.riskBackfillBatch(limit: 2).map(\.id) == ["waiting", "unknown"])
  #expect(try await store.message("header")?.needsRiskBackfill == false)

  // An unassessed body in the normal inference queue cannot become Safe through backfill.
  try await store.backfillRisk("waiting", previousAnalysis: nil, result: nil, attention: false,
                               review: true, riskBand: .safe)
  #expect(try await store.nextAnalysis()?.id == "waiting")
  let waiting = try #require(try await store.message("waiting"))
  #expect(waiting.riskBand == nil && waiting.attention && !waiting.review && !waiting.needsRiskBackfill)
  try await store.backfillRisk("unknown", previousAnalysis: legacyUnknown, result: legacyUnknown,
                               attention: true, review: true, riskBand: nil)

  let reopened = try MessageStore(file: url)
  #expect(try await reopened.riskBackfillBatch(limit: 10).map(\.id) == ["promotion", "impersonation"])
  let replacement = Data(#"{"risk":"scam"}"#.utf8)
  try await reopened.backfillRisk("impersonation", previousAnalysis: legacyUnknown, result: replacement,
                                  attention: false, review: true, riskBand: .scam)
  #expect(try await reopened.message("impersonation")?.analysis == legacyOrdinary)
  try await reopened.backfillRisk("impersonation", previousAnalysis: legacyOrdinary, result: replacement,
                                  attention: true, review: true, riskBand: .scam)
  // A result saved after reading the batch wins over the older bridge snapshot.
  try await reopened.analyze("promotion", result: replacement, attention: true, review: true, riskBand: .scam)
  try await store.backfillRisk("promotion", previousAnalysis: legacySpam, result: legacySpam,
                               attention: false, review: false, riskBand: .suspicious)
  let updated = try #require(try await reopened.message("impersonation"))
  #expect(updated.historical && updated.flagged && updated.review && !updated.needsRiskBackfill)
  #expect(updated.location == MailLocation(account, "INBOX", 42, 1))
  #expect(try await reopened.page(filter: .risk(.scam), search: "from:example synthetic").map(\.id)
          == ["promotion", "impersonation"])
  #expect(try await reopened.riskBackfillBatch(limit: 10).isEmpty)

  // A metadata-only correction can be written before the first full-body fetch.
  try await reopened.analyze("header", result: legacyUnknown, attention: true, review: true)
  let header = try #require(try await reopened.message("header"))
  try await reopened.upsert(header, body: Data([7]), text: "Newly downloaded body")
  #expect(try await reopened.riskBackfillBatch(limit: 1).map(\.id) == ["header"])
  #expect(try await reopened.message("header")?.analysis == legacyUnknown)
}

@Test func riskFiltersSearchAndPaginateAcrossAccountsAndFolders() async throws {
  let url = try temporaryDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let store = try MessageStore(file: url)
  let accounts = [UUID(), UUID()]
  let bands: [RiskBand?] = [.safe, .suspicious, .scam, nil]
  for i in 0..<24 {
    let index = i / 4
    let row = IndexedMessage(
      id: String(i), location: MailLocation(accounts[index % 2], index % 3 == 0 ? "INBOX" : "Archive", 1, UInt32(i)),
      timestamp: Int64(i), sender: "sender@example.test", subject: "Digest", snippet: "",
      thread: "thread", read: false, flagged: false, historical: true, complete: true, header: Data())
    try await store.upsert(row, body: Data([9]), text: "Synthetic body")
    try await store.analyze(row.id, result: Data([8]), attention: false, review: false, riskBand: bands[i % 4])
  }
  #expect(try await store.page(filter: .all).count == 24)
  #expect(try await store.page(filter: .risk(.safe)).count == 6)
  #expect(try await store.page(filter: .risk(.scam), search: "unmatched").isEmpty)
  #expect(try await store.page(filter: .risk(.scam), search: "from:example synth", limit: 2, offset: 2)
    .map(\.id) == ["14", "10"])
  let database = try Database(url)
  let plan = try database.query(
    "EXPLAIN QUERY PLAN SELECT id FROM messages WHERE risk_band=? ORDER BY stamp DESC,id LIMIT 100",
    [.text("scam")]) { string($0, 3) }
  #expect(plan.contains { $0.contains("byRiskBand") })
  let pending = try #require(try await store.message("4"))
  try await store.queueAnalysis(pending.id)
  try await store.upsert(pending, body: Data([9]), text: "Synthetic body")
  #expect(try await store.nextAnalysis()?.id == pending.id)
  #expect(try await store.message(pending.id)?.riskBand == nil)
  try await store.queueAnalysis("1")
  #expect(try await store.page(filter: .risk(.suspicious)).contains { $0.id == "1" })
}

@Test func accountInboxRiskAndPriorityApplyBeforeEveryPage() async throws {
  let url = try temporaryDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let store: any MailRepository = try MessageStore(file: url)
  let work = UUID(), personal = UUID()
  let assessed = Data(#"{"result":{"risk":"ordinary","source":"local","processingComplete":true}}"#.utf8)
  func seed(_ id: String, _ uid: UInt32, _ stamp: Int64, _ band: RiskBand?, attention: Bool = false,
            at account: UUID? = nil, in folder: String = "Inbox") async throws {
    let row = IndexedMessage(id: id, location: MailLocation(account ?? work, folder, 1, uid),
      timestamp: stamp, sender: "someone@example.test", subject: "Notice", snippet: "",
      thread: id, read: false, flagged: false, historical: true, complete: true, header: Data())
    try await store.upsert(row, body: Data([1]), text: "Synthetic body")
    if let band {
      try await store.analyze(id, result: assessed, attention: attention, review: false, riskBand: band,
                              smartTags: band == .safe ? [.newsletter] : [])
    }
  }
  try await seed("action", 1, 1, .safe, attention: true)
  try await seed("muted", 2, 2, .safe, attention: true)
  try await seed("stale", 3, 3, .safe, attention: true)
  try await seed("a", 4, 4, .safe)
  try await seed("z", 5, 4, .safe)
  try await seed("pending", 6, 5, .safe, attention: true)
  try await seed("unassessed", 7, 6, nil)
  try await seed("warning", 8, 7, .suspicious, attention: true)
  try await seed("scam", 9, 8, .scam, attention: true)
  try await seed("personal", 10, 9, .scam, at: personal)
  try await seed("archive", 11, 10, .scam, in: "Archive")
  try await seed("needs-review", 12, 0, .safe, attention: true)
  let muted = try #require(try await store.message("muted"))
  #expect(try await store.correctAssessment(muted, result: assessed, attention: false, review: false,
                                            riskBand: .safe, smartTags: [.newsletter]))
  let needsReview = try #require(try await store.message("needs-review"))
  #expect(try await store.correctAssessment(needsReview, result: assessed, attention: true, review: true,
                                            riskBand: nil, smartTags: []))
  try await store.queueAnalysis("pending")
  let database = try Database(url)
  try database.run("UPDATE messages SET risk_policy_version=0 WHERE id=?", [.text("stale")])

  let inbox = MailFilter.accountInbox(work)
  let ranked = try await store.page(filter: inbox, sort: .importantFirst)
  #expect(ranked.map(\.id) == ["action", "scam", "warning", "unassessed", "pending", "a", "z", "stale", "muted", "needs-review"])
  #expect(ranked.filter(\.isPriorityForList).map(\.id) == ["action"])
  #expect(try await store.page(filter: inbox, limit: 1, sort: .importantFirst).map(\.id) == ["action"])
  #expect(try await store.page(filter: inbox, search: "from:example synth", limit: 2, offset: 1, risk: .safe,
                               sort: .importantFirst).map(\.id) == ["a", "z"])
  #expect(try await store.page(filter: inbox, search: "absent", risk: .scam).isEmpty)
  #expect(try await store.page(filter: inbox, risk: .scam).map(\.id) == ["scam"])
  #expect(try await store.page(filter: .inbox, risk: .scam).map(\.id) == ["personal", "scam"])
  #expect(try await store.page(filter: .tag(.newsletter), risk: .scam).isEmpty)
  #expect(try await store.page(filter: .risk(.safe), risk: .suspicious).isEmpty)
  #expect(try await store.page(filter: inbox, risk: .safe, sort: .oldest).map(\.id) == ["action", "muted", "a", "z"])
  #expect(try await store.page(filter: inbox, risk: .safe).map(\.id) == ["a", "z", "muted", "action"])
}

@Test func providerUIDMatchesStayInsideTheirMailboxGeneration() async throws {
  let url = try temporaryDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let store: any MailRepository = try MessageStore(file: url)
  let work = UUID(), other = UUID()
  func seed(_ id: String, _ location: MailLocation, _ date: Int64, _ band: RiskBand) async throws {
    let row = IndexedMessage(id: id, location: location, timestamp: date, sender: "test@example.test",
      subject: "Update", snippet: "", thread: id, read: false, flagged: false, historical: true,
      complete: true, header: Data())
    try await store.upsert(row, body: Data([1]), text: "Local content")
    try await store.analyze(id, result: Data([1]), attention: id == "old-action", review: false, riskBand: band)
  }
  let inbox = MailFilter.folder(work, "INBOX")
  try await seed("old-action", MailLocation(work, "INBOX", 2, 1), 1, .safe)
  try await seed("new", MailLocation(work, "INBOX", 2, 2), 8, .safe)
  try await seed("scam", MailLocation(work, "INBOX", 2, 3), 9, .scam)
  try await seed("old-generation", MailLocation(work, "INBOX", 1, 4), 10, .safe)
  try await seed("other-folder", MailLocation(work, "Sent", 2, 4), 11, .safe)
  try await seed("other-account", MailLocation(other, "INBOX", 2, 4), 12, .safe)
  let many = MailUIDMatch(validity: 2, uids: Array(1...40_000))
  #expect(try await store.page(filter: inbox, limit: 1, risk: .safe, sort: .importantFirst, matching: many)
    .map(\.id) == ["old-action"])
  #expect(try await store.page(filter: inbox, risk: .safe, matching: many).map(\.id) == ["new", "old-action"])
  #expect(try await store.page(filter: .inbox, matching: many).isEmpty)
  #expect(try await store.page(filter: inbox, matching: MailUIDMatch(validity: 2, uids: [])).isEmpty)
  let subset = MailUIDMatch(validity: 2, uids: [3, 5, 5, 2, 4, 6])
  #expect(try await store.page(filter: inbox, sort: .oldest, matching: subset).map(\.id) == ["new", "scam"])
  #expect(try await store.uncachedSearchUIDs(account: work, folder: "INBOX", matching: subset, limit: 2) == [5, 4])
}
