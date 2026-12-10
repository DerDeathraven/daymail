import Foundation
import Testing

@testable import MailStore

private func archiveDatabase() throws -> URL {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  return directory.appending(path: "archive.db")
}

private func archived(_ uid: UInt32, _ account: UUID, folder: String = "Archive",
                      historical: Bool = true, complete: Bool = true) -> IndexedMessage {
  IndexedMessage(id: "m-\(uid)", location: MailLocation(account, folder, 1, uid),
                 timestamp: Int64(uid), sender: "shop@example.test", subject: "Receipt", snippet: "",
                 thread: "shop", read: true, flagged: false, historical: historical, complete: complete,
                 header: Data([31]))
}

private func assessment(_ risk: String = "ordinary", source: String = "local",
                        complete: Bool = true, revision: Int = 0) throws -> Data {
  try JSONSerialization.data(withJSONObject: ["result": ["risk": risk, "source": source,
    "processingComplete": complete, "reviewReasons": ["Folder awaits owner approval."]],
    "fixture": revision] as [String: Any], options: .sortedKeys)
}

@Test func accountRevisionsSelectOnlyChangedContextAndRetainThePriorAssessment() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let first = UUID(), second = UUID(), store = try MessageStore(file: url)
  let old = try assessment("suspicious")
  for (uid, account) in [(UInt32(1), first), (UInt32(2), second)] {
    let row = archived(uid, account)
    try await store.upsert(row, body: Data([1]), text: "Synthetic upload request")
    try await store.analyze(row.id, result: old, attention: true, review: true,
                            riskBand: .suspicious, smartTags: [], revision: "base-context-old")
  }
  let reopened = try MessageStore(file: url)
  #expect(try await reopened.archiveCandidates(currentRevision: "base-context-old", account: second,
                                              limit: 6, cachedOnly: true).isEmpty)
  let changed = try await reopened.archiveCandidates(currentRevision: "base-context-new", account: first,
                                                      limit: 6, cachedOnly: true)
  #expect(changed.map(\.id) == ["m-1"])
  #expect(changed.first?.analysis == old && changed.first?.analysisRevision == "base-context-old")
  let row = try #require(changed.first)
  #expect(try await reopened.finishArchiveAnalysis(row, result: old, attention: true, review: true,
    riskBand: .suspicious, smartTags: [], revision: "base-context-new"))
  #expect(try await reopened.archiveCandidates(currentRevision: "base-context-new", account: first,
                                              limit: 6, cachedOnly: true).isEmpty)
  #expect(try await reopened.archiveCandidates(currentRevision: "base", account: first,
                                              limit: 6, cachedOnly: true).first?.id == "m-1")
  #expect(try await reopened.message("m-2")?.analysisRevision == "base-context-old")
}

@Test func migratesVersionTwoArchiveAndResumesWithoutLosingOldAssessments() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let account = UUID(), old = try assessment()
  let database = try Database(url)
  try database.execute(MessageStore.versionOneSchema)
  try database.execute(MessageStore.versionTwoMigration)
  try database.run("""
    INSERT INTO messages(id,account,folder,validity,uid,stamp,sender,subject,snippet,thread,seen,flagged,
      historical,complete,header,analysis,attention,review,pending,risk_band,risk_policy_version)
    VALUES('prior',?,'INBOX',123,17,1,'user@example.test','receipt','','thread',1,0,0,1,x'77',?,1,1,0,NULL,1)
    """, [.text(account.uuidString), .bytes(old)])
  try database.execute("INSERT INTO bodies VALUES('prior',x'12')")
  let store = try MessageStore(file: url)
  let prior = try #require(try await store.archiveCandidates(currentRevision: "new", limit: 1).first)
  #expect(!prior.historical && prior.analysis == old && prior.analysisRevision == nil)
  #expect(prior.needsTagBackfill && prior.smartTags.isEmpty && prior.review)
  try await store.backfillRisk(prior.id, previousAnalysis: old, result: old,
                               attention: true, review: true, riskBand: nil)
  try await store.backfillTags(prior.id, previousAnalysis: Data([6]), tags: [.delivery])
  #expect(try await store.message(prior.id)?.needsTagBackfill == true)
  try await store.backfillTags(prior.id, previousAnalysis: old, tags: [.shopping])
  // An ordinary assessment held only for filing can appear in Shopping without a green safe band.
  #expect(try await store.page(filter: .tag(.shopping)).first?.riskBand == nil)
  let reopened = try MessageStore(file: url)
  let again = try #require(try await reopened.archiveCandidates(currentRevision: "new", limit: 1).first)
  #expect(!again.needsTagBackfill && again.smartTags == [.shopping])
  #expect(try await reopened.finishArchiveAnalysis(again, result: old, attention: true, review: true,
                                                   riskBand: nil, smartTags: [.shopping], revision: "new"))
  #expect(try await reopened.archiveCandidates(currentRevision: "new", limit: 1).isEmpty)
  #expect(try await reopened.archiveCandidates(currentRevision: "next", limit: 1).first?.analysisRevision == "new")
  #expect(try await reopened.body(prior.id) == Data([0x12]))
  try await reopened.analyze(prior.id, result: old, attention: true, review: true, riskBand: nil, smartTags: [.important])
  #expect(try await reopened.message(prior.id)?.analysisRevision == "new")
  #expect(try await reopened.message(prior.id)?.smartTags == [.important])
}

@Test func separatesNewMailFromArchiveAndDefersRetriesAcrossRestart() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let account = UUID(), store = try MessageStore(file: url)
  for row in [archived(1, account, complete: false), archived(2, account),
              archived(3, account, historical: false), archived(4, account, historical: false),
              archived(5, account, historical: false, complete: false)] {
    try await store.upsert(row, body: row.complete ? Data([1]) : nil, text: "work")
  }
  #expect(try await store.missingBodies(account: account, folder: "Archive", since: 0, historical: false) == [5])
  #expect(try await store.nextAnalysis()?.id == "m-4")
  #expect(try await store.nextAnalysis(historical: true)?.id == "m-2")
  #expect(Set(try await store.archiveCandidates(currentRevision: "abc", limit: 10).map(\.id))
          == ["m-1", "m-2"])
  #expect(try await store.archiveCandidates(currentRevision: "abc", limit: 1, cachedOnly: true).map(\.id) == ["m-2"])
  let later = Date().addingTimeInterval(3600)
  try await store.deferArchive("m-4", until: later)
  try await store.deferArchive("m-1", until: later)
  let reopen = try MessageStore(file: url)
  #expect(try await reopen.nextAnalysis(historical: false)?.id == "m-3")
  #expect(try await reopen.archiveCandidates(limit: 10).allSatisfy { $0.id != "m-1" })
  #expect(try await reopen.missingBodies(account: account, folder: "Archive", since: 0, historical: true).isEmpty)
  try await reopen.queueAnalysis("m-4")
  #expect(try await reopen.nextRequestedAnalysis()?.id == "m-4")
  #expect(try await reopen.nextAnalysis(historical: false)?.id == "m-3")
  try await reopen.deferArchive("m-1", until: .distantPast)
  #expect(try await reopen.archiveCandidates(limit: 10).contains { $0.id == "m-1" })
}

@Test func migratesAndResumesOnlyCachedNewsletterTagRepairs() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let account = UUID(), oldStore = try MessageStore(file: url)
  let result: [String: Any] = ["risk": "ordinary", "source": "local", "processingComplete": true,
                               "category": "Newsletters"]
  let original = try JSONSerialization.data(withJSONObject: ["result": result])
  let ownerHeld = try JSONSerialization.data(withJSONObject: ["result": result, "correction": ["review": true]])
  for i in 1...11 {
    let uid = UInt32(i), row = archived(uid, account, folder: i == 7 ? "Junk" : "INBOX")
    try await oldStore.upsert(row, body: Data([UInt8(i)]), text: "")
    let blob = switch i {
    case 3: try assessment()             // A different category.
    case 4: Data([0xff, 0x00, 0x80])    // A malformed legacy assessment.
    case 8: ownerHeld
    default: original
    }
    let band: RiskBand? = i == 1 ? nil : (i == 5 ? .suspicious : .safe)
    try await oldStore.analyze(row.id, result: blob, attention: true, review: band == nil, riskBand: band,
                               smartTags: i == 6 ? [.newsletter] : [.important], revision: "completed")
  }
  try await oldStore.queueAnalysis("m-2")
  try await oldStore.setArchiveExcluded(true, account: account, folder: "Junk")
  try await oldStore.deferArchive("m-11", until: .distantFuture)
  let database = try Database(url)
  try database.execute("""
    DELETE FROM bodies WHERE id='m-9';
    DROP INDEX cachedNewsletterTags;
    PRAGMA user_version=3;
    """)

  let store = try MessageStore(file: url)
  let latest = try #require(try await store.cachedTagBackfillBatch(limit: 1).first)
  #expect(latest.id == "m-11" && latest.smartTags == [.important] && latest.analysisRevision == "completed")
  #expect(try await store.cachedTagBackfillBatch(limit: 20).map(\.id) == ["m-11", "m-10", "m-1"])
  #expect(try await store.cachedTagBackfillBatch(limit: 0).isEmpty)
  #expect(try await store.finishCachedTagBackfill(latest, tags: [.newsletter, .important]))
  #expect(try await !store.finishCachedTagBackfill(latest, tags: nil))
  #expect(try await store.message(latest.id)?.analysis == original)
  #expect(try await store.message(latest.id)?.smartTags == [.newsletter, .important])
  #expect(try database.query("SELECT archive_after>0 FROM messages WHERE id='m-11'", []) { string($0, 0) }.first == "1")

  let reopened = try MessageStore(file: url)
  let remaining = try await reopened.cachedTagBackfillBatch(limit: 5)
  #expect(remaining.map(\.id) == ["m-10", "m-1"])
  let noEvidence = try #require(remaining.first)
  #expect(try await reopened.finishCachedTagBackfill(noEvidence, tags: nil))
  #expect(try await reopened.message(noEvidence.id)?.smartTags == [.important])
  let moved = try #require(remaining.last)
  try await reopened.relocate(moved.id, from: moved.location, to: MailLocation(account, "Archive", 2, 1))
  #expect(try await !reopened.finishCachedTagBackfill(moved, tags: []))
  let current = try #require(try await reopened.cachedTagBackfillBatch(limit: 1).first)
  try await reopened.queueAnalysis(current.id)
  #expect(try await !reopened.finishCachedTagBackfill(current, tags: [.newsletter]))
  #expect(try await reopened.cachedTagBackfillBatch(limit: 10).isEmpty)
  #expect(try await reopened.message("m-6")?.smartTags == [.newsletter])
}

@Test func versionSixCacheAcceptsCodexNewsletterAssessments() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let previous = try MessageStore(file: url)
  let row = archived(1, UUID())
  try await previous.upsert(row, body: Data([1]), text: "Publication")
  let database = try Database(url)
  try database.execute("""
    DROP INDEX cachedNewsletterTags;
    CREATE INDEX cachedNewsletterTags ON messages(stamp DESC,id)
      WHERE tags_current=0 AND json_extract(CAST(analysis AS TEXT),'$.result.source') IN ('local','cloud');
    PRAGMA user_version=6;
    """)
  let upgraded = try MessageStore(file: url)
  let blob = Data(#"{"result":{"risk":"ordinary","category":"Newsletters","source":"codex","processingComplete":true}}"#.utf8)
  try await upgraded.analyze(row.id, result: blob, attention: false, review: false, riskBand: .safe,
                             smartTags: [.newsletter], revision: "completed")
  #expect(try await upgraded.message(row.id)?.smartTags == [.newsletter])
  try database.run("UPDATE messages SET tags_current=0 WHERE id=?", [.text(row.id)])
  #expect(try await upgraded.cachedTagBackfillBatch(limit: 1).first?.id == row.id)
}

@Test func explicitRetryRetainsItsIntentThroughDeferralExclusionAndRestart() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let account = UUID(), store = try MessageStore(file: url), blob = try assessment()
  for row in [archived(1, account, historical: false), archived(2, account)] {
    try await store.upsert(row, body: Data([2]), text: "package")
    try await store.queueAnalysis(row.id)
  }
  try await store.deferArchive("m-2", until: .distantFuture)
  let reopened = try MessageStore(file: url)
  #expect(try await reopened.nextAnalysis(historical: false) == nil)
  #expect(try await reopened.nextAnalysis(historical: true) == nil)
  #expect(try await reopened.archiveCandidates(currentRevision: "new", limit: 4).isEmpty)
  #expect(try await reopened.nextRequestedAnalysis()?.id == "m-1")
  try await reopened.analyze("m-1", result: blob, attention: true, review: false, riskBand: .safe,
                             smartTags: [], revision: "new")
  #expect(try await reopened.nextRequestedAnalysis() == nil)
  try await reopened.setArchiveExcluded(true, account: account, folder: "Archive")
  #expect(try await reopened.nextRequestedAnalysis() == nil)
  try await reopened.queueAnalysis("m-2")
  #expect(try await reopened.nextRequestedAnalysis()?.id == "m-2")
  #expect(try await reopened.nextAnalysis()?.id == "m-2")
  #expect(try await reopened.archiveCandidates(currentRevision: "next", limit: 4).isEmpty)
}

@Test func correctionAndInferenceCannotOverwriteEachOthersWork() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let account = UUID(), store = try MessageStore(file: url), row = archived(1, account, historical: false)
  let old = try assessment(), corrected = try assessment(revision: 1), updated = try assessment(revision: 2)
  try await store.upsert(row, body: Data([2]), text: "package")
  let arrival = try #require(try await store.nextAnalysis(historical: false))
  try await store.queueAnalysis(row.id)
  #expect(try await !store.finishAnalysis(arrival, result: old, attention: true, review: false, riskBand: .safe,
                                          smartTags: [.shopping], revision: "v1", archive: false))
  let requested = try #require(try await store.nextRequestedAnalysis())
  try await store.deferArchive(row.id, until: .distantFuture)
  #expect(try await store.correctAssessment(requested, result: corrected, attention: true, review: true,
                                           riskBand: .safe, smartTags: [.shopping]))
  let amended = try #require(try await store.message(row.id))
  #expect(amended.analysisPending && amended.analysisRequested && amended.smartTags.isEmpty)
  #expect(amended.analysisRevision == nil && amended.riskBand == nil)
  #expect(try await store.nextRequestedAnalysis() == nil)
  #expect(try await !store.finishAnalysis(requested, result: old, attention: true, review: false, riskBand: .safe,
                                          smartTags: [.shopping], revision: "v1", archive: false))
  #expect(try await store.finishAnalysis(amended, result: updated, attention: true, review: true, riskBand: nil,
                                         smartTags: [], revision: "v2", archive: false))
  #expect(try await !store.correctAssessment(amended, result: corrected, attention: true, review: true,
                                            riskBand: nil, smartTags: []))
  let latest = try #require(try await store.message(row.id))
  #expect(latest.analysisRevision == "v2" && !latest.analysisPending && !latest.analysisRequested)
  #expect(latest.analysis == updated)
}

@Test func publishesTagsOnlyWithEligibleAnalysesAndCompareAndSwap() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let store = try MessageStore(file: url), account = UUID()
  let row = archived(1, account), original = try assessment(), newer = try assessment(revision: 1)
  try await store.upsert(row, body: Data([2]), text: "package")
  let pending = try #require(try await store.nextAnalysis(historical: true))
  #expect(pending.analysisPending && pending.smartTags.isEmpty)
  try await store.analyze(row.id, result: original, attention: false, review: false, riskBand: .safe,
                          smartTags: [.delivery, .shopping, .delivery], revision: "1")
  #expect(try await store.message(row.id)?.smartTags == [.shopping, .delivery])
  #expect(try await !store.finishArchiveAnalysis(pending, result: newer, attention: true, review: false,
                                                 riskBand: .safe, smartTags: [.important], revision: "2"))
  let oldLocation = try #require(try await store.message(row.id))
  let spamFolder = MailLocation(account, "Junk", 3, 10)
  try await store.relocate(row.id, from: row.location, to: spamFolder, archiveExcluded: true)
  #expect(try await store.page(filter: .tag(.delivery)).isEmpty)
  #expect(try await store.archiveCandidates(currentRevision: "2", limit: 10).isEmpty)
  #expect(try await !store.finishArchiveAnalysis(oldLocation, result: newer, attention: false, review: false,
                                                 riskBand: .safe, smartTags: [.delivery], revision: "2"))
  try await store.setArchiveExcluded(false, account: account, folder: "Junk")
  let ready = try #require(try await store.archiveCandidates(currentRevision: "2", limit: 1).first)
  #expect(ready.location == spamFolder && ready.analysis == original && ready.analysisRevision == "1")
  #expect(try await store.finishArchiveAnalysis(ready, result: newer, attention: true, review: false,
                                                riskBand: .safe, smartTags: [.important], revision: "2"))
  #expect(try await store.page(filter: .tag(.important), search: "from:example pack").first?.id == row.id)
  try await store.queueAnalysis(row.id)
  #expect(try await store.page(filter: .tag(.important)).isEmpty)
  #expect(try await store.message(row.id)?.analysisRevision == "2")
  for (blob, band) in [(try assessment("spam"), RiskBand.safe), (try assessment("unknown"), .safe),
                       (try assessment("scam"), .safe), (try assessment("suspicious"), .safe),
                       (try assessment(complete: false), .safe), (try assessment(source: "review"), .safe),
                       (original, .suspicious), (original, .scam)] {
    try await store.analyze(row.id, result: blob, attention: true, review: true,
                            riskBand: band, smartTags: [.newsletter], revision: "2")
    #expect(try await store.message(row.id)?.smartTags.isEmpty == true)
  }
}

@Test func tagSearchPagesRemainOrderedAcrossAccountsAndVerifiedMoves() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let store = try MessageStore(file: url), accounts = [UUID(), UUID()], blob = try assessment()
  for i in 1...12 {
    let row = archived(UInt32(i), accounts[i % 2], folder: i % 3 == 0 ? "INBOX" : "Archive")
    try await store.upsert(row, body: Data([1]), text: "Package")
    try await store.analyze(row.id, result: blob, attention: false, review: false, riskBand: .safe,
                            smartTags: [.shopping, .delivery], revision: "abc")
  }
  let latest = try #require(try await store.message("m-12"))
  try await store.relocate(latest.id, from: latest.location, to: MailLocation(accounts[0], "Orders", 9, 36))
  let reopened = try MessageStore(file: url)
  #expect(try await reopened.page(filter: .tag(.shopping), search: "from:example pack", limit: 3, offset: 2)
    .map(\.id) == ["m-10", "m-9", "m-8"])
  #expect(try await reopened.page(filter: .tag(.delivery)).first?.location.folder == "Orders")
  #expect(try await reopened.archiveCandidates(currentRevision: "abc", limit: 10).isEmpty)
  #expect(try await reopened.archiveCandidates(currentRevision: "001", limit: 2).count == 2)
  let database = try Database(url)
  for tag in SmartTag.allCases {
    let plan = try database.query("""
      EXPLAIN QUERY PLAN SELECT id FROM messages WHERE \(tag.predicate) ORDER BY stamp DESC,id LIMIT 100
      """, []) { string($0, 3) }
    #expect(plan.contains { $0.contains("byTag_" + tag.rawValue) })
  }
  let stalePlan = try database.query("""
    EXPLAIN QUERY PLAN SELECT id FROM messages INDEXED BY archiveRevision WHERE archive_excluded=0 AND complete=1 AND pending=0
      AND analysis IS NOT NULL AND analysis_revision<? AND tags_current=1 AND archive_after<=?
      ORDER BY analysis_revision,archive_after,stamp DESC,id LIMIT 1
    """, [.text("abc"), .number(100)]) { string($0, 3) }
  #expect(stalePlan.contains { $0.contains("archiveRevision") && $0.contains("SEARCH") }, "\(stalePlan)")
}

@Test func provisionalReviewSurvivesDeferralWithoutFinishingOrOverwritingAReplacement() async throws {
  let url = try archiveDatabase()
  defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
  let store = try MessageStore(file: url), fresh = archived(7, UUID(), folder: "INBOX", historical: false)
  try await store.upsert(fresh, body: Data([1]), text: "synthetic invoice")
  let arrival = try #require(try await store.nextAnalysis(historical: false))
  let local = try assessment("suspicious"), review = (result: local, attention: true, review: true, riskBand: RiskBand.suspicious as RiskBand?)
  #expect(try await store.deferAnalysis(arrival, until: .distantFuture, provisional: review))
  let reopened = try MessageStore(file: url)
  let provisional = try #require(try await reopened.message(arrival.id))
  #expect(provisional.analysis == local && provisional.review && provisional.attention && provisional.riskBand == .suspicious)
  #expect(provisional.analysisRevision == nil && provisional.analysisPending && !provisional.analysisRequested && provisional.smartTags.isEmpty)
  #expect(try await reopened.nextAnalysis(historical: false) == nil)
  #expect(try await !reopened.deferAnalysis(arrival, until: .distantPast, provisional: nil))
  #expect(try await !reopened.deferAnalysis(provisional, until: .distantPast, provisional: review))
  try await reopened.queueAnalysis(arrival.id)
  let retry = try #require(try await reopened.nextRequestedAnalysis())
  let final = try assessment("ordinary", source: "codex")
  #expect(try await reopened.finishAnalysis(retry, result: final, attention: false, review: false,
    riskBand: .safe, smartTags: [], revision: "completed", archive: false))
  #expect(try await !reopened.deferAnalysis(retry, until: .distantFuture, provisional: review))
  let completed = try #require(try await reopened.message(arrival.id))
  #expect(completed.analysis == final && completed.analysisRevision == "completed" && !completed.analysisPending)
}
