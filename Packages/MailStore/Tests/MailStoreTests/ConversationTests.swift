import Foundation
import Testing

@testable import MailStore

private struct ThreadFixture {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let account = UUID()
  let store: MessageStore
  var database: URL { directory.appending(path: "history.sqlite") }

  init() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    store = try MessageStore(file: directory.appending(path: "history.sqlite"))
  }

  @discardableResult
  func insert(_ uid: UInt32, wire: String? = nil, refs: [String] = [], folder: String = "INBOX",
              account other: UUID? = nil, sender: String = "contact@example.test", sent: Bool = false,
              draft: Bool = false, flag: Bool? = nil, parent: String? = nil,
              complete: Bool = true, text: String = "budget") async throws -> IndexedMessage {
    var header: [String: Any] = ["references": refs, "to": [], "cc": [], "replyTo": []]
    header["messageID"] = wire
    var row = IndexedMessage(id: "m\(uid)", location: .init(other ?? account, folder, 9, uid),
                             timestamp: Int64(uid), sender: sender, subject: "Re: A meeting", snippet: "",
                             thread: "unused", read: false, flagged: false, historical: true, complete: complete,
                             header: try JSONSerialization.data(withJSONObject: header))
    row.isConversationSent = sent
    row.isConversationDraft = draft
    row.conversationDraftFlag = flag
    row.localReplyParentID = parent
    let id = try await store.upsert(row, body: complete ? Data(text.utf8) : nil, text: text)
    return try #require(try await store.message(id))
  }
}

@Test func unreadDayCountsMessagesBeforeGroupingAndPagination() async throws {
  let f = try ThreadFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let other = UUID()
  _ = try await f.insert(99)
  let first = try await f.insert(100, wire: "start@example.test")
  let reply = try await f.insert(101, wire: "reply@example.test", refs: ["start@example.test"])
  let read = try await f.insert(102, wire: "read@example.test", refs: ["start@example.test"])
  try await f.store.updateFlags(read.id, read: true, flagged: nil)
  _ = try await f.insert(103, account: other)
  _ = try await f.insert(104, folder: "Sent")
  _ = try await f.insert(105, sender: "held@example.test")
  try await f.store.addAnnoyanceRule(AnnoyanceRule(kind: .sender, value: "held@example.test"))
  _ = try await f.insert(106)
  let day = DateInterval(start: Date(timeIntervalSince1970: 100), duration: 6)
  let filter = MailFilter.unreadInbox(account: f.account, day: day)
  #expect(try await f.store.unreadInboxCounts(on: day) == [f.account.uuidString: 2, other.uuidString: 1])
  for sort in [MailListOrder.newest, .oldest, .importantFirst] {
    #expect(try await f.store.conversationPage(filter: filter, limit: 1, sort: sort).map(\.id) == [reply.id])
    #expect(try await f.store.conversationPage(filter: filter, limit: 1, offset: 1, sort: sort).isEmpty)
  }
  try await f.store.updateFlags(reply.id, read: true, flagged: nil)
  #expect(try await f.store.conversationPage(filter: filter).first?.id == first.id)
  #expect(try await f.store.unreadInboxCounts(on: DateInterval(start: day.end, duration: 10)) == [f.account.uuidString: 1])
}

@Test func conversationsResolveLateParentsAcrossFoldersAndDeduplicateMailboxCopies() async throws {
  let f = try ThreadFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let third = try await f.insert(3, wire: "<third@example.test>", refs: ["<second@EXAMPLE.TEST>"])
  let first = try await f.insert(1, wire: "first@example.test", folder: "Archive")
  let second = try await f.insert(2, wire: "<second@example.test>", folder: "Gesendet", complete: false)
  let local = try await f.insert(4, wire: "<local@example.test>", folder: "Gesendet", parent: "<third@example.test>")
  let copy = try await f.insert(5, wire: "<second@example.test>", folder: "All Mail")
  let draft = try await f.insert(6, wire: "<draft@example.test>", refs: ["<first@example.test>"], folder: "Drafts", draft: true)
  let other = try await f.insert(7, wire: "<first@example.test>", account: UUID())
  _ = try await f.insert(8) // Same subject and no headers.
  try await f.store.setConversationFolderRole(account: f.account, folder: "Gesendet", sent: true, draft: false)
  try await f.store.enrichConversationHeaders(second.id, at: second.location, references: ["<first@example.test>"])
  try await f.store.enrichConversationHeaders(second.id, at: second.location, references: ["<first@example.test>"])
  _ = try await f.insert(2, wire: "<second@example.test>", folder: "Gesendet", complete: false)
  let history = try await f.store.conversationMembers(first)
  #expect(history.map(\.id) == [first.id, second.id, third.id, local.id])
  #expect(history.map(\.isConversationSent) == [false, true, false, true])
  #expect(history.allSatisfy { $0.conversationCount == 4 && !$0.read })
  let fromCopy = try await f.store.conversationMembers(copy)
  #expect(fromCopy.map(\.id) == [first.id, copy.id, third.id, local.id])
  #expect(fromCopy.contains { $0.id == copy.id && $0.isConversationSent })
  #expect(!fromCopy.contains { $0.id == second.id })
  #expect(try await f.store.conversationMembers(draft).map(\.id) == [draft.id])
  #expect(try await f.store.conversationMembers(other).map(\.id) == [other.id])
  #expect(try await f.store.conversationPage(filter: .all).count == 4)
  let flagged = try await f.insert(9, wire: "flag@example.test", refs: ["third@example.test"], flag: true)
  try await f.store.setConversationFolderRole(account: f.account, folder: "INBOX", sent: false, draft: false)
  #expect(try await f.store.conversationMembers(flagged).map(\.id) == [flagged.id])
  try await f.store.enrichConversationHeaders(flagged.id, at: flagged.location, references: [], draftFlag: false)
  #expect(try await f.store.conversationMembers(flagged).count == 5)
  #expect(try await f.store.conversationPage(filter: .account(f.account)).first { $0.thread == history[0].thread }?.conversationCount == 5)
  try await f.store.removeFolder(account: f.account, folder: "Gesendet")
  #expect(try await f.store.message(copy.id)?.isConversationSent == true)
}

@Test func upgradedConversationsBackfillCachedHeadersAndRetainLegacyUserData() async throws {
  let f = try ThreadFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let prior = try await f.insert(1, wire: "<root@example.test>")
  let second = try await f.insert(2, wire: "<reply@example.test>", refs: ["<root@example.test>"])
  let third = try await f.insert(3, wire: "<third@example.test>", refs: ["<reply@example.test>"])
  _ = try await f.insert(4)
  let other = try await f.insert(5, wire: "<separate@example.test>")
  let draft = try await f.insert(6, wire: "<draft@example.test>", refs: ["root@example.test", "separate@example.test"],
                                 folder: "Brouillons", draft: true)
  try await f.store.put([f.account.uuidString: ["Brouillons": "drafts"]], bucket: "roles", key: "all")
  let saved = Data(#"{"correction":{"attention":false}}"#.utf8)
  try await f.store.analyze(prior.id, result: saved, attention: false, review: true)
  let db = try Database(f.database)
  try db.execute("""
    DROP TRIGGER dotMessageChanged;
    DROP TRIGGER queueSummaryOnInsert;
    DROP TRIGGER queueSummaryOnUpdate;
    DROP TRIGGER summaryHeldInsert;
    DROP TRIGGER summaryHeldDelete;
    DROP TRIGGER summarySentFolderInserted;
    DROP TRIGGER summarySentFolderChanged;
    DROP TRIGGER summarySentCopies;
    DROP TRIGGER summaryEnvelopeEdited;
    DROP TRIGGER summaryBodyEdited;
    DROP TRIGGER summaryPromptChanged;
    DROP TABLE summary_sources;
    DROP TABLE mail_summaries;
    DROP TABLE summary_backfill;
    DROP TRIGGER updateProfileWork;
    DROP INDEX profileWire;
    DROP TRIGGER removeConversationTokens;
    DROP TRIGGER moveConversationTokens;
    DROP TABLE conversation_tokens;
    DROP TABLE conversation_folder_roles;
    ALTER TABLE messages DROP COLUMN wire_id;
    ALTER TABLE messages DROP COLUMN conversation_sent;
    ALTER TABLE messages DROP COLUMN conversation_draft;
    ALTER TABLE messages DROP COLUMN conversation_draft_flag;
    ALTER TABLE messages DROP COLUMN conversation_local_parent;
    UPDATE messages SET thread=id;
    UPDATE messages SET header=x'FF',thread='wire:root@example.test' WHERE id='m4';
    PRAGMA user_version=5;
    """)
  // Interrupt a later batch after the first 500 row updates commit.
  try db.execute("""
    WITH RECURSIVE seq(n) AS (SELECT 10 UNION ALL SELECT n+1 FROM seq WHERE n<512)
    INSERT INTO messages(id,account,folder,validity,uid,stamp,sender,subject,snippet,thread,seen,flagged,
      historical,complete,header,attention,review,pending)
    SELECT 'legacy-'||n,account,'Archive',2,n,stamp,sender,subject,snippet,'legacy',seen,flagged,
      historical,complete,x'FF',attention,review,pending FROM seq JOIN messages ON messages.id='m4';
    CREATE TRIGGER interrupt_history_upgrade BEFORE UPDATE OF thread ON messages WHEN NEW.id='legacy-511'
      BEGIN SELECT RAISE(FAIL,'synthetic interrupted batch'); END;
    """)
  #expect(throws: StoreError.self) { try MessageStore(file: f.database) }
  #expect(try db.query("SELECT cursor FROM conversation_migration", []) { string($0, 0) } == ["500"])
  try db.execute("DROP TRIGGER interrupt_history_upgrade")
  let migrated = try MessageStore(file: f.database)
  #expect(try db.query("SELECT cursor FROM conversation_migration", []) { string($0, 0) }.isEmpty)
  #expect(try await migrated.conversationMembers(third).map(\.id) == [prior.id, second.id, third.id])
  #expect(try await migrated.conversationMembers(other).map(\.id) == [other.id])
  #expect(try await migrated.conversationMembers(draft).map(\.id) == [draft.id])
  #expect(try await migrated.page(filter: .inbox).count == 5)
  #expect(try await migrated.conversationPage(filter: .inbox).map(\.id) == [other.id, "m4", third.id])
  #expect(try await migrated.message(prior.id)?.analysis == saved)
  #expect(try await migrated.body(prior.id) == Data("budget".utf8))
  #expect(try await migrated.message(prior.id)?.location == prior.location)
}

@Test func longConversationSearchAndSortGroupBeforePaginationAndApplyVisibilityBeforeCounting() async throws {
  let f = try ThreadFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let root = try await f.insert(1, wire: "<root@example.test>", text: "localmatch")
  for uid: UInt32 in 2...105 {
    _ = try await f.insert(uid, wire: "<\(uid)@example.test>", refs: ["root@example.test"],
                           sender: uid == 104 ? "held@example.test" : "another@example.test", text: "localmatch")
  }
  let single = try await f.insert(106, wire: "<onemore@example.test>", text: "provideronly")
  _ = try await f.insert(107, wire: "<other@example.test>", text: "other")
  let group = try await f.store.conversationMembers(root)
  #expect(group.count == 105 && group.first?.id == root.id && group.last?.id == "m105")
  try await f.store.analyze(root.id, result: Data("{}".utf8), attention: true, review: false, riskBand: .safe)
  #expect(try await f.store.thread(root).count == 100)
  try await f.store.addAnnoyanceRule(.init(kind: .sender, value: "held@example.test"))
  #expect(try await f.store.conversationPage(filter: .annoyance).map(\.conversationCount) == [1])
  let provider = MailFolderMatch(account: f.account, folder: "INBOX", matching: .init(validity: 9, uids: [105,106]))
  let first = try #require(try await f.store.conversationPage(filter: .all, search: "localmatch", limit: 1,
    sort: .importantFirst, serverMatches: [provider]).first)
  #expect(first.id == "m105" && first.conversationCount == 104 && first.isPriorityForList)
  #expect(try await f.store.conversationPage(filter: .all, search: "localmatch", limit: 1, offset: 1,
    sort: .importantFirst, serverMatches: [provider]).map(\.id) == [single.id])
  #expect(try await f.store.conversationPage(filter: .all, sort: .oldest).first?.id == "m105")
  #expect(try await f.store.conversationPage(filter: .risk(.safe)).first?.id == root.id)
}

@Test func withdrawingDraftEvidenceSplitsOnlyItsConversationAndPreservesConfirmedSends() async throws {
  let f = try ThreadFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let first = try await f.insert(1, wire: "a@example.test")
  let second = try await f.insert(2, wire: "b@example.test")
  let local = try await f.insert(3, wire: "c@example.test", folder: "Sent", sent: true, parent: "a@example.test")
  let tentative = try await f.insert(4, wire: "d@example.test", refs: ["a@example.test","b@example.test"],
                                     folder: "Working")
  #expect(try await f.store.conversationMembers(first).count == 4)
  try await f.store.enrichConversationHeaders(tentative.id, at: tentative.location, references: [], draftFlag: true)
  #expect(try await f.store.conversationMembers(first).map(\.id) == [first.id, local.id])
  #expect(try await f.store.conversationMembers(second).map(\.id) == [second.id])
  try await f.store.enrichConversationHeaders(tentative.id, at: tentative.location, references: [], draftFlag: false)
  #expect(try await f.store.conversationMembers(second).count == 4)
  try await f.store.setConversationFolderRole(account: f.account, folder: "Working", sent: false, draft: true)
  #expect(try await f.store.conversationMembers(first).map(\.id) == [first.id, local.id])
  #expect(try await f.store.conversationMembers(second).map(\.id) == [second.id])
}

@Test func newestPageKeepsBinaryThreadIdentityAndCountsOnlyMatchingPriority() async throws {
  let f = try ThreadFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let root = try await f.insert(1, wire: "a@example.test", folder: "Archive")
  _ = try await f.insert(2, wire: "b@example.test", refs: ["a@example.test"])
  _ = try await f.insert(3, wire: "c@example.test", refs: ["a@example.test"])
  _ = try await f.insert(4, wire: "caf\u{00e9}@example.test")
  _ = try await f.insert(5, wire: "cafe\u{0301}@example.test")
  try await f.store.analyze(root.id, result: Data("{}".utf8), attention: true, review: false, riskBand: .safe)
  let db = try Database(f.database)
  try db.execute("UPDATE messages SET stamp=100")
  let first = try await f.store.conversationPage(filter: .inbox, limit: 1)
  #expect(first.map(\.id) == ["m2"])
  #expect(first.first?.conversationCount == 3 && first.first?.isPriorityForList == false)
  #expect(try await f.store.conversationPage(filter: .inbox, limit: 2, offset: 1).map(\.id) == ["m4", "m5"])
  let all = try await f.store.conversationPage(filter: .all, limit: 3)
  #expect(all.map(\.id) == ["m1", "m4", "m5"] && all.first?.isPriorityForList == true)
  let matches = [
    MailFolderMatch(account: f.account, folder: "Archive", matching: .init(validity: 9, uids: [1, 2])),
    MailFolderMatch(account: f.account, folder: "INBOX", matching: .init(validity: 9, uids: [4, 4])),
    MailFolderMatch(account: f.account, folder: "INBOX", matching: .init(validity: 10, uids: [5])),
    MailFolderMatch(account: UUID(), folder: "INBOX", matching: .init(validity: 9, uids: [3])),
  ]
  let remote = try await f.store.conversationPage(filter: .all, search: "absent", serverMatches: matches)
  #expect(remote.map(\.id) == ["m1", "m4"] && remote.first?.conversationCount == 3)
}
