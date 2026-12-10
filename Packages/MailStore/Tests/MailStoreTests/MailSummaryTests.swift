import Foundation
import SQLite3
import Testing
@testable import MailStore

private struct SummaryFixture {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let account = UUID()
  let store: MessageStore
  var file: URL { directory.appending(path: "mail.sqlite") }

  init() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    store = try MessageStore(file: directory.appending(path: "mail.sqlite"))
  }

  func insert(_ uid: UInt32, wire: String, refs: [String] = [], folder: String = "INBOX", complete: Bool = true,
              historical: Bool = false, draft: Bool = false, other: UUID? = nil,
              sender: String = "maya@agency.example", timestamp: Int64? = nil) async throws -> IndexedMessage {
    let location = MailLocation(other ?? account, folder, 1, uid)
    let header = try JSONSerialization.data(withJSONObject: ["messageID": wire, "references": refs])
    var row = IndexedMessage(id: "m\(uid)", location: location, timestamp: timestamp ?? Int64(uid), sender: sender,
      subject: "Subject \(uid)", snippet: "Synthetic body", read: false, flagged: false,
      historical: historical, complete: complete, header: header)
    row.archiveExcluded = ["Sent","Trash","Drafts"].contains(folder)
    row.isConversationSent = folder == "Sent"
    row.isConversationDraft = draft
    _ = try await store.upsert(row, body: complete ? Data("Body \(uid)".utf8) : nil, text: row.snippet)
    return try #require(try await store.message(row.id))
  }

  func drain() async throws {
    for _ in 0..<90 {
      guard let work = try await store.nextMailSummary(now: .now, cachedOnly: true) else { return }
      let summary: String
      switch work {
      case let .message(turn): summary = "Digest \(turn.message.id)"
      case let .conversation(thread): summary = thread.singleMessageSummary ?? thread.messages.map(\.id).joined(separator: ",")
      }
      #expect(try await store.finishMailSummary(work, summary: summary))
    }
    Issue.record("Summary queue failed to drain")
  }
}

@Test func mailSummaryPublishesBeforeOpenAndRetainsLastRecapOnAppend() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let original = try await f.insert(1, wire: "a@studio.example")
  let job = try #require(try await f.store.nextMailSummary(now: .now, cachedOnly: true))
  #expect(try await f.store.finishMailSummary(job, summary: "Maya asked about Tuesday."))
  let first = try await f.store.cachedMailSummaries(for: original)
  #expect(first.message == "Maya asked about Tuesday." && first.conversation == first.message)
  #expect(first.conversationThroughMessage == first.message && !first.conversationPending)
  #expect(try await f.store.nextMailSummary(now: .now, cachedOnly: true) == nil)

  let reply = try await f.insert(2, wire: "b@studio.example", refs: ["a@studio.example"], folder: "Sent", complete: false)
  let pending = try await f.store.cachedMailSummaries(for: reply)
  #expect(pending.conversation == first.conversation && pending.conversationPending)
  #expect(pending.conversationThroughMessage == nil)
  _ = try await f.store.upsert(reply, body: Data("Confirmed Sent contents".utf8), text: "Confirmed Sent contents")
  #expect(try await f.store.cachedMailSummaries(for: reply) == pending)
  _ = try await f.store.upsert(reply, body: Data("Updated Sent contents".utf8), text: "Updated Sent contents")
  #expect(try await f.store.cachedMailSummaries(for: reply) == pending)
  // An extra archive copy of this new turn can arrive, hydrate, then disappear before inference.
  let extra = try await f.insert(4, wire: "b@studio.example", folder: "Archive", complete: false)
  _ = try await f.store.upsert(extra, body: Data("Updated Sent contents".utf8), text: "Updated Sent contents")
  #expect(try await f.store.cachedMailSummaries(for: extra) == pending)
  try await f.store.forgetMessage(extra.id, at: extra.location)
  #expect(try await f.store.cachedMailSummaries(for: reply) == pending)
  try await f.drain()
  let recap = try await f.store.cachedMailSummaries(for: reply)
  #expect(recap.message == "Digest m2" && recap.conversationThroughMessage == "m1,m2")
  #expect(try await f.store.cachedMailSummaries(for: original).conversationThroughMessage == nil)
  let archiveCopy = try await f.insert(3, wire: "b@studio.example", folder: "Archive")
  try await f.drain()
  #expect(try await f.store.cachedMailSummaries(for: archiveCopy).message == recap.message)
  #expect(try await f.store.cachedMailSummaries(for: reply).conversation == "m1,m2")

  let restarted = try MessageStore(file: f.file)
  #expect(try await restarted.cachedMailSummaries(for: reply) == recap)
  #expect(try await restarted.nextMailSummary(now: .now, cachedOnly: false) == nil)
}

@Test func publishedRecapInvalidatesForCoveredCopiesAndTiedTimestamps() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let original = try await f.insert(1, wire: "a@studio.example")
  let coveredCopy = try await f.insert(4, wire: "a@studio.example", folder: "Archive", timestamp: 5)
  let followUp = try await f.insert(2, wire: "b@studio.example", refs: ["a@studio.example"])
  try await f.drain()
  #expect(try await f.store.cachedMailSummaries(for: original).conversation == "m1,m2")
  // The edited physical copy looks newer than the latest summarized turn.
  _ = try await f.store.upsert(coveredCopy, body: Data("Edited copy".utf8), text: "Edited copy")
  #expect(try await f.store.cachedMailSummaries(for: followUp).conversation == nil)
  try await f.drain()
  _ = try await f.insert(3, wire: "tied@studio.example", refs: ["a@studio.example"], timestamp: 2)
  #expect(try await f.store.cachedMailSummaries(for: followUp).conversation == nil)
}

@Test func versionNineUpdatesRecapGuardsWithoutRequeueingCompletedMail() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let original = try await f.insert(1, wire: "a@studio.example")
  try await f.drain()
  let db = try Database(f.file)
  try db.execute("DROP TRIGGER summarySourceChanged; PRAGMA user_version=9;")
  let migrated = try MessageStore(file: f.file)
  #expect(try await migrated.cachedMailSummaries(for: original).conversation == "Digest m1")
  #expect(try await migrated.nextMailSummary(now: .now, cachedOnly: false) == nil)
  _ = try await migrated.upsert(original, body: Data("Edited original".utf8), text: "Edited original")
  #expect(try await migrated.cachedMailSummaries(for: original).conversation == nil)
  #expect(try db.query("PRAGMA user_version", []) { sqlite3_column_int($0,0) } == [11])
}

@Test func summaryWorkRejectsStaleBodiesSharedAccountsAndPromptChanges() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let news = try await f.insert(1, wire: "issue@acme.example", sender: "newsletter@acme.example")
  try await f.store.put(["settings":["summaryBasePrompt":"Old"]], bucket: "account", key: f.account.uuidString)
  let old = try #require(try await f.store.nextMailSummary(now: .now, cachedOnly: true))
  _ = try await f.store.upsert(news, body: Data("Updated contents".utf8), text: "Updated contents")
  #expect(try await !f.store.finishMailSummary(old, summary: "Obsolete"))
  let modified = try #require(try await f.store.nextMailSummary(now: .now, cachedOnly: true))
  try await f.store.deferMailSummary(modified, until: Date().addingTimeInterval(3600))
  #expect(try await !f.store.finishMailSummary(modified, summary: "Late"))
  let retry = try #require(try await f.store.nextMailSummary(now: Date().addingTimeInterval(7200), cachedOnly: true))
  try await f.store.put(["settings":["summaryBasePrompt":"New"]], bucket: "account", key: f.account.uuidString)
  #expect(try await !f.store.finishMailSummary(retry, summary: "Old guidance"))
  try await f.drain()
  let foreign = try await f.insert(2, wire: "issue@acme.example", other: UUID())
  #expect(try await f.store.cachedMailSummaries(for: foreign).message == nil)
  let draft = try await f.insert(3, wire: "draft@acme.example", refs: ["issue@acme.example"], folder: "Drafts", draft: true)
  let trash = try await f.insert(4, wire: "junk@acme.example", folder: "Trash")
  try await f.drain()
  #expect(try await f.store.cachedMailSummaries(for: draft).conversation == nil)
  #expect(try await f.store.cachedMailSummaries(for: trash).message == nil)
  #expect(try await f.store.cachedMailSummaries(for: foreign).conversation == "Digest m2")
  try await f.store.forgetAccount(f.account)
  #expect(try await f.store.cachedMailSummaries(for: news).message == nil)
}

@Test func summariesRespectHeldMembershipDuringWorkAndAfterRuleChanges() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let a = try await f.insert(1, wire: "a@example.org", sender: "one@outside.example")
  let b = try await f.insert(2, wire: "b@example.org", refs: ["a@example.org"])
  try await f.drain()
  #expect(try await f.store.cachedMailSummaries(for: a).conversation == "m1,m2")
  let rule = try AnnoyanceRule(kind: .sender, value: b.sender)
  try await f.store.addAnnoyanceRule(rule)
  #expect(try await f.store.cachedMailSummaries(for: a).conversation == nil)
  #expect(try await f.store.cachedMailSummaries(for: b).message == nil)
  let held = try #require(try await f.store.message(b.id))
  #expect(held.isAnnoyanceHeld)
  try await f.drain()
  #expect(try await f.store.cachedMailSummaries(for: held).conversation == "Digest m2")
  #expect(try await f.store.cachedMailSummaries(for: a).conversation == "Digest m1")
  let visibleRows = try await f.store.readerConversation(a).members
  #expect(visibleRows.map { $0.message.id } == [a.id])
  #expect(visibleRows.map(\.summary) == ["Digest m1"])
  let heldRows = try await f.store.readerConversation(held).members
  #expect(heldRows.map { $0.message.id } == [b.id])
  #expect(heldRows.map(\.summary) == ["Digest m2"])
  try await f.store.removeAnnoyanceRule(rule.id)
  #expect(try await f.store.cachedMailSummaries(for: held).conversation == nil)
  try await f.drain()
  #expect(try await f.store.cachedMailSummaries(for: b).conversation == "m1,m2")
}

@Test func summaryBackfillOrdersFreshMailFirstAndBoundsConversationEvidence() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  for uid in 1...10 {
    _ = try await f.insert(UInt32(uid), wire: "m\(uid)@example.org",
                           refs: uid == 1 ? [] : ["m1@example.org"], historical: true)
  }
  let db = try Database(f.file)
  try db.execute("DELETE FROM summary_sources; DELETE FROM mail_summaries; PRAGMA user_version=8;")
  let restarted = try MessageStore(file: f.file)
  let fresh = try await f.insert(11, wire: "m11@example.org", refs: ["m1@example.org"])
  let work = try #require(try await restarted.nextMailSummary(now: .now, cachedOnly: true, includeHistorical: false))
  guard case let .message(turn) = work else { Issue.record("Expected a new message"); return }
  #expect(turn.message.id == fresh.id)
  #expect(try await restarted.finishMailSummary(work, summary: "Latest"))
  var checked = false
  for _ in 0..<15 {
    guard let job = try await restarted.nextMailSummary(now: .now, cachedOnly: true) else { break }
    if case let .conversation(thread) = job {
      #expect(thread.hasEarlierMessages)
      #expect(thread.messages.map(\.id) == (4...11).map { "m\($0)" })
      checked = true
    }
    #expect(try await restarted.finishMailSummary(job, summary: "Prepared"))
  }
  #expect(checked)
  let reopened = try MessageStore(file: f.file)
  #expect(try await reopened.nextMailSummary(now: .now, cachedOnly: false) == nil)
  #expect(try db.query("SELECT COUNT(*) FROM summary_backfill", []) { sqlite3_column_int($0,0) } == [0])
}

@Test func pendingReaderRecapsArePreparedAheadOfUnrelatedArchiveWithoutBypassingRetries() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let older = try await f.insert(1, wire: "interview@example.org", historical: true)
  let reply = try await f.insert(2, wire: "reply@example.org", refs: ["interview@example.org"], folder: "Sent", historical: true)
  _ = try await f.insert(3, wire: "unrelated@example.org", historical: true)
  let draft = try await f.insert(4, wire: "draft@example.org", folder: "Drafts", historical: true, draft: true)
  let db = try Database(f.file)
  try db.execute("DELETE FROM summary_sources; DELETE FROM mail_summaries;")
  let fresh = try await f.insert(5, wire: "new@example.org")
  let readerIDs = [older.id, reply.id, draft.id]
  func next() async throws -> MailSummaryWork? {
    try await f.store.nextMailSummary(now: .now, cachedOnly: true, includeHistorical: false, readerMessageIDs: readerIDs)
  }
  let first = try #require(try await next())
  guard case let .message(turn) = first else { Issue.record("Expected an incoming email"); return }
  #expect(turn.message.id == fresh.id)
  #expect(try await f.store.finishMailSummary(first, summary: "A new message."))
  let second = try #require(try await next())
  guard case let .message(received) = second else { Issue.record("Expected the opened email"); return }
  #expect(received.message.id == older.id && second.historical)
  try await f.store.deferMailSummary(second, until: Date().addingTimeInterval(3600))
  let third = try #require(try await next())
  guard case let .message(sent) = third else { Issue.record("Expected the sent reply"); return }
  #expect(sent.message.id == reply.id)
  #expect(try await f.store.finishMailSummary(third, summary: "Proposed an interview."))
  #expect(try await next() == nil)
}

@Test func explicitPriorityPersistsAndPutsTheLastPromotedThreadFirst() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let anchor = try await f.insert(1, wire: "start@example.org", historical: true)
  let completed = try #require(try await f.store.nextMailSummary(now: .now, cachedOnly: true))
  #expect(try await f.store.finishMailSummary(completed, summary: "Already prepared."))
  for uid: UInt32 in 2...12 {
    _ = try await f.insert(uid, wire: "turn\(uid)@example.org", refs: ["start@example.org"],
                           folder: uid == 12 ? "Sent" : "INBOX", historical: true)
  }
  // Only ready notes and their projections existed at the time of this simulated upgrade.
  let db = try Database(f.file)
  try db.execute("""
    DELETE FROM summary_sources WHERE id!='m1';
    DROP INDEX summaryPromotions;
    DROP TRIGGER summarySourceChanged;
    ALTER TABLE mail_summaries DROP COLUMN priority;
    PRAGMA user_version=10;
    """)
  let migrated = try MessageStore(file: f.file)
  let other = try await f.insert(13, wire: "separate@example.org", historical: true)
  _ = try await f.insert(14, wire: "turn12@example.org", refs: ["start@example.org"], folder: "Archive", historical: true)
  _ = try await f.insert(15, wire: "foreign@example.org", refs: ["start@example.org"], historical: true, other: UUID())
  let draft = try await f.insert(16, wire: "draft@example.org", refs: ["start@example.org"], folder: "Drafts", draft: true)
  func progress(_ store: MessageStore, _ row: IndexedMessage) async throws -> MailSummaryQueueProgress? {
    try await store.mailSummaryQueueProgress(for: row.id, held: false, now: .now, cachedOnly: true)
  }
  #expect(try await progress(migrated, draft) == nil)
  #expect(try await progress(migrated, anchor) == .init(total: 12, ready: 1, promoted: 0, ahead: nil, retryAt: nil))
  // Reading the legacy headers didn't enqueue or backfill any work.
  #expect(try db.query("SELECT COUNT(*) FROM summary_sources WHERE id='m2'", []) { sqlite3_column_int($0,0) } == [0])
  #expect(try await migrated.promoteMailSummaries(for: draft.id, held: false) == 0)
  #expect(try await migrated.promoteMailSummaries(for: anchor.id, held: false) == 11)
  #expect(try await migrated.promoteMailSummaries(for: other.id, held: false) == 1)
  #expect(try await progress(migrated, anchor) == .init(total: 12, ready: 1, promoted: 11, ahead: 1, retryAt: nil))
  #expect(try await migrated.promoteMailSummaries(for: anchor.id, held: false) == 11)
  let future = try await f.insert(17, wire: "new@example.org", refs: ["start@example.org"])
  let reopened = try MessageStore(file: f.file)
  #expect(try await progress(reopened, anchor) == .init(total: 13, ready: 1, promoted: 11, ahead: 0, retryAt: nil))
  #expect(try await progress(reopened, other) == .init(total: 1, ready: 0, promoted: 1, ahead: 11, retryAt: nil))
  var processed: [String] = []
  while let work = try await reopened.nextPromotedMailSummary(now: .now, cachedOnly: true) {
    guard case let .message(turn) = work else { Issue.record("Expected an individual recap"); return }
    processed.append(turn.message.id)
    #expect(try await reopened.finishMailSummary(work, summary: "Prepared."))
  }
  #expect(processed == (2...12).reversed().map { "m\($0)" } + [other.id])
  #expect(try await reopened.cachedMailSummaries(for: anchor).message == "Already prepared.")
  #expect(try await reopened.cachedMailSummaries(for: future).message == nil)
  #expect(try await progress(reopened, anchor) == .init(total: 13, ready: 12, promoted: 0, ahead: nil, retryAt: nil))
}

@Test func promotedRecapsRespectRetryCacheAndHeldBoundaries() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let open = try await f.insert(1, wire: "open@example.org", historical: true, sender: "maya@example.net")
  let offline = try await f.insert(2, wire: "offline@example.org", refs: ["open@example.org"],
                                   complete: false, historical: true, sender: "maya@example.net")
  let held = try await f.insert(3, wire: "held@example.org", refs: ["open@example.org"], sender: "agency@example.net")
  try await f.store.addAnnoyanceRule(try AnnoyanceRule(kind: .sender, value: held.sender))
  _ = try await f.insert(4, wire: "arrival@example.org")
  func progress(_ row: IndexedMessage, held: Bool = false, now: Date = .now,
                cachedOnly: Bool = true) async throws -> MailSummaryQueueProgress? {
    try await f.store.mailSummaryQueueProgress(for: row.id, held: held, now: now, cachedOnly: cachedOnly)
  }
  #expect(try await progress(held) == nil)
  #expect(try await progress(held, held: true)?.total == 1)
  #expect(try await f.store.promoteMailSummaries(for: held.id, held: false) == 0)
  #expect(try await f.store.promoteMailSummaries(for: open.id, held: false) == 2)
  let retry = try #require(try await f.store.nextMailSummary(now: .now, cachedOnly: true, includeHistorical: false))
  guard case let .message(turn) = retry else { Issue.record("Expected a visible turn"); return }
  #expect(turn.message.id == open.id)
  let deadline = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3600)
  try await f.store.deferMailSummary(retry, until: deadline)
  #expect(try await f.store.promoteMailSummaries(for: open.id, held: false) == 2)
  #expect(try await f.store.nextPromotedMailSummary(now: .now, cachedOnly: true) == nil)
  #expect(try await progress(open) == .init(total: 2, ready: 0, promoted: 2, ahead: nil, retryAt: nil))
  #expect(try await progress(open, cachedOnly: false)?.ahead == 0)
  let fetch = try #require(try await f.store.nextPromotedMailSummary(now: .now, cachedOnly: false))
  guard case let .message(header) = fetch else { Issue.record("Expected the uncached turn"); return }
  #expect(header.message.id == offline.id)
  _ = try await f.store.upsert(offline, body: Data("Hydrated".utf8), text: "Hydrated")
  #expect(try await !f.store.finishMailSummary(fetch, summary: "Stale"))
  let hydrated = try #require(try await f.store.nextPromotedMailSummary(now: .now, cachedOnly: true))
  #expect(try await f.store.finishMailSummary(hydrated, summary: "Current"))
  #expect(try await progress(open) == .init(total: 2, ready: 1, promoted: 1, ahead: nil, retryAt: deadline))
  #expect(try await progress(open, now: deadline) == .init(total: 2, ready: 1, promoted: 1, ahead: 0, retryAt: nil))
  let due = try #require(try await f.store.nextPromotedMailSummary(now: deadline, cachedOnly: true))
  #expect(try await f.store.finishMailSummary(due, summary: "Retried"))
  #expect(try await f.store.promoteMailSummaries(for: open.id, held: false) == 0)
  #expect(try await progress(open) == .init(total: 2, ready: 2, promoted: 0, ahead: nil, retryAt: nil))
  #expect(try await f.store.promoteMailSummaries(for: held.id, held: true) == 1)
}

@Test func promotedHeaderKeepsItsPlaceWhenHydrationDiscoversItsThread() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let previous = try await f.insert(1, wire: "previous@example.org")
  var header = try await f.insert(2, wire: "", complete: false, historical: true)
  #expect(header.wireID == nil)
  #expect(try await f.store.promoteMailSummaries(for: header.id, held: false) == 1)
  let old = try #require(try await f.store.nextPromotedMailSummary(now: .now, cachedOnly: false))
  header.header = try JSONSerialization.data(withJSONObject: [
    "messageID": "actual@example.org", "references": ["previous@example.org"]
  ])
  _ = try await f.store.upsert(header, body: Data("Hydrated".utf8), text: "Hydrated")
  #expect(try await !f.store.finishMailSummary(old, summary: "Stale"))
  let new = try #require(try await f.store.nextPromotedMailSummary(now: .now, cachedOnly: true))
  guard case let .message(turn) = new else { Issue.record("Expected the hydrated message"); return }
  #expect(turn.message.id == header.id && turn.message.wireID == "actual@example.org")
  #expect(turn.message.thread == previous.thread)
  #expect(try await f.store.finishMailSummary(new, summary: "Prepared"))
  #expect(try await f.store.nextPromotedMailSummary(now: .now, cachedOnly: true) == nil)
}

@Test func summaryQueuePositionCountsOnlyRunnablePromotions() async throws {
  let f = try SummaryFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let target = try await f.insert(1, wire: "target@example.org")
  let competitor = try await f.insert(2, wire: "competitor@example.org")
  _ = try await f.insert(3, wire: "uncached@example.org", refs: ["competitor@example.org"], complete: false)
  let now = Date(timeIntervalSince1970: 1_000)
  let retry = now.addingTimeInterval(60)
  func ahead(at time: Date, cachedOnly: Bool) async throws -> Int? {
    try await f.store.mailSummaryQueueProgress(for: target.id, held: false, now: time, cachedOnly: cachedOnly)?.ahead
  }
  #expect(try await f.store.promoteMailSummaries(for: target.id, held: false) == 1)
  #expect(try await f.store.promoteMailSummaries(for: competitor.id, held: false) == 2)
  #expect(try await ahead(at: now, cachedOnly: false) == 2)
  #expect(try await ahead(at: now, cachedOnly: true) == 1)
  let next = try #require(try await f.store.nextPromotedMailSummary(now: now, cachedOnly: true))
  guard case let .message(turn) = next else { Issue.record("Expected an individual recap"); return }
  #expect(turn.message.id == competitor.id)
  try await f.store.deferMailSummary(next, until: retry)
  #expect(try await ahead(at: now, cachedOnly: true) == 0)
  #expect(try await ahead(at: retry, cachedOnly: true) == 1)
  #expect(try await ahead(at: now, cachedOnly: false) == 1)
}
