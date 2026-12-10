import Foundation
import SQLite3
import Testing

@testable import MailStore

private struct ProfileFixture {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let account = UUID()
  let store: MessageStore
  var url: URL { directory.appending(path: "profiles.sqlite") }
  let person = ProfileParticipant(address: "Maya@acme.test", displayName: "Maya", detail: "Recruiter")
  let publisher = ProfileParticipant(address: "updates@acme.test", displayName: "Acme", kind: .newsletter,
                                     organizationKey: "acme.test", authenticatedDomain: "acme.test")

  init() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    store = try MessageStore(file: directory.appending(path: "profiles.sqlite"))
  }

  func insert(_ uid: UInt32, wire: String, sent: Bool = false, folder: String = "INBOX", other: UUID? = nil,
              complete: Bool = true, historical: Bool = false) async throws -> String {
    var m = IndexedMessage(id: "m\(uid)", location: .init(other ?? account, folder, 1, uid),
                           timestamp: Int64(uid), sender: sent ? "me@home.test" : person.address,
                           subject: "Subject \(uid)", snippet: "Synthetic body", read: false, flagged: false,
                           historical: historical, complete: complete,
                           header: try JSONEncoder().encode(["messageID": "<" + wire + "@example.test>"]))
    m.isConversationSent = sent
    return try await store.upsert(m, body: complete ? Data("Synthetic".utf8) : nil, text: m.snippet)
  }

  func index(_ people: [String: ProfileParticipant]) async throws {
    for work in try await store.profileIndexBatch(limit: 100) {
      let participants = people[work.message.id].map { [$0] } ?? []
      #expect(try await store.finishProfileIndex(work, participants: participants))
    }
  }

  func profile(_ p: ProfileParticipant, at id: String? = nil) async throws -> StoredContactProfile? {
    try await store.contactProfile(account: account, address: p.address, messageID: id, before: nil, limit: 50)
  }
}

@Test func personalHistorySpansSubjectsKeepsTheSelectedMailOutAndSurvivesCopyRemoval() async throws {
  let f = try ProfileFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let incoming = try await f.insert(1, wire: "a")
  let copy = try await f.insert(2, wire: "a", folder: "Archive")
  let outgoing = try await f.insert(3, wire: "b", sent: true, folder: "Sent")
  let foreign = try await f.insert(4, wire: "a", other: UUID())
  let bareRecipient = ProfileParticipant(address: f.person.address, displayName: f.person.address)
  try await f.index([incoming:f.person, copy:f.person, outgoing:bareRecipient, foreign:f.person])
  #expect(try await f.profile(f.person, at: outgoing)?.participant == f.person)
  #expect(try await f.profile(f.person)?.participant == f.person)
  guard let first = try await f.profile(f.person, at: incoming) else {
    Issue.record("Missing first-contact profile"); return
  }
  #expect(first.participant.detail == "Recruiter" && first.history.isEmpty)
  var jobs = 0
  while let work = try await f.store.nextProfileSummary(now: Date(), cachedOnly: true) {
    #expect(try await f.store.finishProfileSummary(work, summary: work.message.isConversationSent ? "I replied." : "Maya wrote."))
    jobs += 1
  }
  #expect(jobs == 3)
  let current = try await f.insert(5, wire: "unrelated-subject")
  try await f.index([current:bareRecipient])
  #expect(try await f.profile(f.person, at: current)?.participant == f.person)
  let history = try #require(try await f.profile(f.person, at: current)).history
  #expect(history.map(\.messageID) == [outgoing, incoming] && history.map(\.sent) == [true, false])
  #expect(try await f.profile(f.person, at: copy)?.history.isEmpty == true)
  try await f.store.forgetMessage(incoming, at: .init(f.account,"INBOX",1,1))
  #expect(try await f.profile(f.person)?.history.map(\.messageID) == [outgoing, copy])
  try await f.store.forgetMessage(copy, at: .init(f.account,"Archive",1,2))
  #expect(try await f.profile(f.person)?.history.map(\.messageID) == [outgoing])
  #expect(try await f.profile(f.person, at: foreign) == nil)
  try await f.store.forgetAccount(f.account)
  #expect(try await f.profile(f.person) == nil)
}

@Test func companyCountsAreDatedDailySnapshotsAndAuthenticationIsMessageScoped() async throws {
  let f = try ProfileFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let now = Date()
  let first = try await f.insert(1, wire: "a")
  let second = try await f.insert(2, wire: "b")
  let duplicate = try await f.insert(3, wire: "b", folder: "Archive")
  let recruiter = try await f.insert(4, wire: "personal")
  let other = try await f.insert(5, wire: "foreign", other: UUID())
  try await f.index([first:f.publisher, second:f.publisher, duplicate:f.publisher, recruiter:f.person, other:f.publisher])
  #expect(try await f.profile(f.publisher)?.statistics == nil)
  #expect(try await f.store.refreshProfileStatistics(now: now))
  let snapshot = try #require(try await f.profile(f.publisher, at: second))
  #expect(snapshot.participant.authenticatedDomain == "acme.test")
  #expect(snapshot.history.isEmpty && snapshot.statistics?.received == 2)
  #expect(try await f.profile(f.publisher)?.participant.authenticatedDomain == nil)
  #expect(try await f.profile(f.person)?.statistics == nil)
  let third = try await f.insert(6, wire: "new")
  try await f.index([third:f.publisher])
  #expect(try await !f.store.refreshProfileStatistics(now: now))
  #expect(try await f.profile(f.publisher)?.statistics == snapshot.statistics)
  #expect(try await f.store.refreshProfileStatistics(now: now.addingTimeInterval(86400)))
  #expect(try await f.profile(f.publisher)?.statistics?.received == 3)
  #expect(try await f.profile(f.publisher)?.statistics?.firstReceived.timeIntervalSince1970 == 1)
  #expect(try await f.profile(f.publisher)?.statistics?.lastReceived.timeIntervalSince1970 == 6)
  let unsigned = ProfileParticipant(address: f.publisher.address, displayName: "Acme", kind: .newsletter)
  let fourth = try await f.insert(7, wire: "no-auth")
  try await f.index([fourth: unsigned])
  #expect(try await f.profile(unsigned, at: fourth)?.statistics?.received == 3)
  #expect(try await f.store.refreshProfileStatistics(now: now.addingTimeInterval(2 * 86400)))
  #expect(try await f.profile(unsigned, at: fourth)?.statistics?.received == 4)
  #expect(try await f.profile(f.publisher, at: first)?.statistics?.received == 3)
}

@Test func profileWorkRejectsStaleBodiesReclassificationsAndReceiverSettings() async throws {
  let f = try ProfileFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let old = try await f.insert(1, wire: "m1", complete: false)
  let batch = try await f.store.profileIndexBatch(limit: 1)
  let headerJob = try #require(batch.first)
  let m = try #require(try await f.store.message(old))
  _ = try await f.store.upsert(m, body: Data("Body".utf8), text: "Body")
  #expect(try await !f.store.finishProfileIndex(headerJob, participants: [f.person]))
  try await f.index([old:f.person])
  let first = try #require(try await f.store.nextProfileSummary(now: Date(), cachedOnly: true))
  try await f.store.deferProfileSummary(first, until: Date().addingTimeInterval(3600))
  #expect(try await f.store.nextProfileSummary(now: Date(), cachedOnly: false) == nil)
  #expect(try await !f.store.finishProfileSummary(first, summary: "Late result"))
  let later = try #require(try await f.store.nextProfileSummary(now: Date().addingTimeInterval(7200), cachedOnly: true))
  #expect(try await f.store.finishProfileSummary(later, summary: "Original"))
  _ = try await f.store.upsert(m, body: Data("Edited".utf8), text: "Edited")
  try await f.index([old:f.person])
  let edited = try #require(try await f.store.nextProfileSummary(now: Date(), cachedOnly: true))
  #expect(try await f.profile(f.person)?.history.first?.summary == "Original")
  #expect(try await f.store.finishProfileSummary(edited, summary: "Replacement"))
  let before = ["settings":["trustedAuthService":"mx.acme.test","address":"me@home.test"]]
  try await f.store.put(before, bucket: "account", key: f.account.uuidString)
  try await f.store.analyze(old, result: Data("{}".utf8), attention: false, review: false)
  try await f.index([old:f.publisher])
  #expect(try await f.profile(f.person) == nil)
  #expect(try await f.profile(f.publisher, at: old)?.participant.authenticatedDomain == "acme.test")
  try await f.store.put(["settings":["address":"me@home.test"]], bucket: "account", key: f.account.uuidString)
  #expect(try await f.profile(f.publisher, at: old)?.participant.authenticatedDomain == nil)
  #expect(try await f.store.profileIndexBatch(limit: 1).first?.message.id == old)
}

private final class ProfileQueryTrace {
  var statements: [String] = []
}

private extension MessageStore {
  /// Collect the actual queries issued by the production projection and ask SQLite how each is executed.
  func profilePlans(account: UUID, address: String, messageID: String?) throws -> [String] {
    let capture = ProfileQueryTrace()
    sqlite3_trace_v2(db.handle, UInt32(SQLITE_TRACE_STMT), { _, context, statement, _ in
      guard let statement, let context, let sql = sqlite3_sql(OpaquePointer(statement)) else { return 0 }
      let trace = Unmanaged<ProfileQueryTrace>.fromOpaque(context).takeUnretainedValue()
      trace.statements.append(String(cString: sql))
      return 0
    }, Unmanaged.passUnretained(capture).toOpaque())
    do {
      defer { sqlite3_trace_v2(db.handle, 0, nil, nil) }
      _ = try contactProfile(account: account, address: address, messageID: messageID, before: nil, limit: 21)
    }
    return try capture.statements.flatMap { sql in
      try db.query("EXPLAIN QUERY PLAN " + sql, []) { string($0, 3) }
    }
  }

  // A full scan of the synthetic archive exceeds this SQLite instruction budget before
  // SQLite could return a cached profile. This exercises the actual reader entry point.
  func profileWithinReadBudget(account: UUID, address: String, messageID: String?) throws -> StoredContactProfile? {
    var thousands: Int32 = 8
    return try withUnsafeMutablePointer(to: &thousands) { budget in
      sqlite3_progress_handler(db.handle, 1000, { pointer in
        let counter = pointer!.assumingMemoryBound(to: Int32.self)
        counter.pointee -= 1
        return counter.pointee <= 0 ? 1 : 0
      }, budget)
      defer { sqlite3_progress_handler(db.handle, 0, nil, nil) }
      return try contactProfile(account: account, address: address, messageID: messageID, before: nil, limit: 21)
    }
  }
}

@Test func profileReadsUseIndexedSnapshotsOnLargeArchives() async throws {
  let f = try ProfileFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let db = try Database(f.url)
  try db.transaction {
    try db.run("""
      WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<15000)
      INSERT INTO messages(id,account,folder,validity,uid,stamp,sender,subject,snippet,thread,seen,flagged,
                           historical,complete,header,attention,review,pending)
      SELECT 's'||n,?,'Archive',1,n,n,'synthetic@example.test','Topic','','thread',1,0,1,1,x'7b7d',0,0,0 FROM seq
      """, [.text(f.account.uuidString)])
    try db.run("""
      INSERT INTO profile_sources(id,address,account,logical,stamp,complete,sent,kind,name,detail)
      SELECT id,?,account,'local:'||id,stamp,1,0,'person',CASE WHEN stamp=1 THEN 'Maya' ELSE '' END,
             CASE WHEN stamp=1 THEN 'Recruiter' ELSE '' END FROM messages
      """, [.text(f.person.address)])
    try db.run("""
      INSERT INTO profile_turns(account,address,logical,stamp,historical,cached,pending,summary)
      SELECT account,address,logical,stamp,1,1,0,'Dated synthetic summary.' FROM profile_sources
      """)
  }
  let history = try #require(try await f.store.profileWithinReadBudget(account: f.account, address: f.person.address,
                                                                       messageID: "s15000"))
  #expect(history.history.count == 21 && history.history.first?.messageID == "s14999")
  #expect(history.participant.displayName == "Maya" && history.participant.detail == "Recruiter")
  let compose = try #require(try await f.store.profileWithinReadBudget(account: f.account, address: f.person.address,
                                                                        messageID: nil))
  #expect(compose.history.first?.messageID == "s15000")
  let historyPlan = try await f.store.profilePlans(account: f.account, address: f.person.address, messageID: nil)
  for index in ["profileRecentSender", "profileKnownName", "profileKnownDetail", "profileHistory", "profileSourceTurn"] {
    #expect(historyPlan.contains { $0.contains(index) }, "Missing index: \(index); plan: \(historyPlan)")
  }
  #expect(!historyPlan.contains { $0.contains("SCAN ") || $0.contains("USE TEMP B-TREE") })
  let id = try await f.insert(15001, wire: "newsletter")
  // The large dataset simulates already indexed mail.
  try db.run("UPDATE profile_work SET pending=0 WHERE id!=?", [.text(id)])
  try await f.index([id:f.publisher])
  _ = try await f.store.refreshProfileStatistics(now: Date())
  #expect(try await f.store.profileWithinReadBudget(account: f.account, address: f.publisher.address,
                                                     messageID: id)?.statistics?.received == 1)
  let companyPlan = try await f.store.profilePlans(account: f.account, address: f.publisher.address, messageID: id)
  #expect(companyPlan.contains { $0.contains("SEARCH profile_statistics USING PRIMARY KEY") })
  #expect(!companyPlan.contains { $0.contains("SCAN ") })
}

@Test func oldArchiveIndexingResumesAfterRestartAndNewArrivalsTakePriority() async throws {
  let f = try ProfileFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  _ = try await f.insert(1, wire: "a", historical: true)
  _ = try await f.insert(2, wire: "b", historical: true)
  let db = try Database(f.url)
  // Recreate the state at a v7 -> v8 metadata migration, before any old message is queued.
  try db.execute("DELETE FROM profile_work; PRAGMA user_version=7")
  let reopened = try MessageStore(file: f.url)
  #expect(try db.query("SELECT COUNT(*) FROM profile_work", []) { sqlite3_column_int($0, 0) } == [0])
  let fresh = try await f.insert(3, wire: "fresh")
  let newMail = try #require(try await reopened.profileIndexBatch(limit: 1).first)
  #expect(newMail.message.id == fresh)
  #expect(try await reopened.finishProfileIndex(newMail, participants: [f.publisher]))
  #expect(try await !reopened.refreshProfileStatistics(now: Date()))
  #expect(try await f.profile(f.publisher)?.statistics == nil)
  let resumed = try MessageStore(file: f.url)
  var recovered: [String] = []
  while let work = try await resumed.profileIndexBatch(limit: 1).first {
    recovered.append(work.message.id)
    #expect(try await resumed.finishProfileIndex(work, participants: [f.publisher]))
  }
  #expect(Set(recovered) == ["m1", "m2"])
  #expect(try await resumed.refreshProfileStatistics(now: Date()))
  #expect(try await f.profile(f.publisher)?.statistics?.received == 3)
}

@Test func sentEvidenceReindexesArchiveCopiesAndDraftsLoseCachedHistory() async throws {
  let f = try ProfileFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let alias = ProfileParticipant(address: "alias@home.test", displayName: "Owner alias")
  let archiveCopy = try await f.insert(1, wire: "outgoing", folder: "All Mail")
  try await f.index([archiveCopy:alias])
  #expect(try await f.profile(alias) != nil)
  _ = try await f.insert(2, wire: "outgoing", sent: true, folder: "Sent")
  let jobs = try await f.store.profileIndexBatch(limit: 10)
  #expect(jobs.count == 2 && jobs.allSatisfy(\.message.isConversationSent))
  for job in jobs {
    #expect(try await f.store.finishProfileIndex(job, participants: [f.person]))
  }
  #expect(try await f.profile(alias) == nil)
  let sent = try #require(try await f.store.nextProfileSummary(now: Date(), cachedOnly: true))
  #expect(try await f.store.finishProfileSummary(sent, summary: "I sent my availability."))
  #expect(try await f.profile(f.person)?.history.count == 1)
  try await f.store.enrichConversationHeaders(archiveCopy, at: .init(f.account,"All Mail",1,1),
                                              references: [], draftFlag: true)
  let updated = try await f.store.profileIndexBatch(limit: 10)
  let draft = try #require(updated.first { $0.message.id == archiveCopy })
  #expect(draft.message.isConversationDraft)
  #expect(try await f.store.finishProfileIndex(draft, participants: [f.person]))
  #expect(try await f.store.profileParticipants(messageID: archiveCopy).isEmpty)
  #expect(try await f.profile(f.person)?.history.first?.messageID == "m2")
}

@Test func sentReplyDisplaysPriorPublicationForExactRecipientWithoutInheritingAuthentication() async throws {
  let f = try ProfileFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let publication = ProfileParticipant(address: "hello@acme.test", displayName: "The Acme Weekly",
    kind: .newsletter, organizationKey: "acme.test", authenticatedDomain: "acme.test")
  let bare = ProfileParticipant(address: publication.address, displayName: publication.address)
  let first = try await f.insert(1, wire: "newsletter")
  let issue = try await f.insert(2, wire: "second-publication")
  let reply = try await f.insert(3, wire: "owner-reply", sent: true, folder: "Sent")
  let personal = try await f.insert(4, wire: "later-direct-conversation")
  let recruiter = try await f.insert(5, wire: "different-mailbox-same-domain", sent: true, folder: "Sent")
  try await f.index([first:publication, issue:f.publisher, reply:bare, personal:bare, recruiter:f.person])
  #expect(try await f.store.refreshProfileStatistics(now: Date()))
  let sentProfile = try #require(try await f.profile(bare, at: reply))
  #expect(sentProfile.participant.kind == .newsletter && sentProfile.participant.displayName == "The Acme Weekly")
  #expect(sentProfile.participant.organizationKey == "acme.test" && sentProfile.statistics?.received == 2)
  #expect(sentProfile.participant.authenticatedDomain == nil)
  #expect(try await f.profile(f.person, at: recruiter)?.participant.kind == .person)
  #expect(try await f.profile(bare)?.participant.kind == .person)
}
