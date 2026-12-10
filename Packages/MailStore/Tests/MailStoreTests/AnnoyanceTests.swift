import Foundation
import Testing

@testable import MailStore

private struct SenderFixture {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let account = UUID()
  let sender = "Studio <service@orders.example.test>"
  var database: URL { directory.appending(path: "mail.sqlite") }
  init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }

  @discardableResult
  func insert(_ uid: UInt32, store: MessageStore, sender override: String? = nil, account receiver: UUID? = nil,
              folder: String = "INBOX", complete: Bool = true) async throws -> String {
    let row = IndexedMessage(id: "m-\(uid)", location: .init(receiver ?? account, folder, 1, uid),
      timestamp: Int64(uid), sender: override ?? sender, subject: "Studio notice", snippet: "", thread: "studio",
      read: false, flagged: true, historical: false, complete: complete, header: Data())
    return try await store.upsert(row, body: complete ? Data([1]) : nil, text: "Studio notice")
  }
}

private func verdict(_ category: String = "Work", importance: String = "normal", action: Bool = false,
                     risk: String = "ordinary", source: String = "local", retry: Bool = false,
                     complete: Bool = true, correction: [String: Bool]? = nil) throws -> Data {
  var blob: [String: Any] = ["result": ["risk": risk, "source": source, "processingComplete": complete,
    "retryWhenAvailable": retry, "importance": importance, "actionNeeded": action, "category": category]]
  blob["correction"] = correction
  return try JSONSerialization.data(withJSONObject: blob)
}

@Test func annoyanceRulesUseMailboxAndDNSLabelBoundaries() throws {
  let domain = try AnnoyanceRule(kind: .domain, value: "  EXAMPLE.test. ")
  #expect(domain.value == "example.test")
  #expect(domain.matches(sender: "Studio <service@ORDERS.example.test>"))
  #expect(!domain.matches(sender: "example.test <news@unrelatedexample.test>"))
  #expect(!domain.matches(sender: "\"sales@orders.example.test\" <news@unrelated.test>"))
  #expect(!domain.matches(sender: "first@unrelated.test, Name <sales@example.test>"))
  #expect(!domain.matches(sender: "First <first@unrelated.test>, Last <sales@example.test>"))
  #expect(!domain.matches(sender: #""A" <a@other.test>, "B" <b@example.test>"#))
  #expect(domain.matches(sender: #""Studio, Sales" <sales@example.test>"#))
  #expect(!domain.matches(sender: "info@example.test.evil.test"))
  let sender = try AnnoyanceRule(kind: .sender, value: "Team <mail+updates@Example.test>")
  #expect(sender.matches(sender: "MAIL+UPDATES@example.test"))
  #expect(!sender.matches(sender: "mail@example.test"))
  let unicode = try AnnoyanceRule(kind: .domain, value: "bücher.example")
  #expect(unicode.matches(sender: "Shop <orders@xn--bcher-kva.example>"))
  for invalid in ["*", "test", "example..test", ".example.test", "https://example.test", "mail@example.test", "-shop.example"] {
    #expect(throws: StoreError.self) { try AnnoyanceRule(kind: .domain, value: invalid) }
  }
  for invalid in ["Company", "two@@example.test", "a@bad,team.test", "name@example.test\nBcc: other@example.test"] {
    #expect(throws: StoreError.self) { try AnnoyanceRule(kind: .sender, value: invalid) }
  }
}

@Test func annoyanceRoutingIsImmediateDurableAndReversible() async throws {
  let fixture = try SenderFixture()
  defer { try? FileManager.default.removeItem(at: fixture.directory) }
  let store = try MessageStore(file: fixture.database)
  let account2 = UUID()
  let address = try AnnoyanceRule(kind: .sender, value: fixture.sender)
  let company = try AnnoyanceRule(kind: .domain, value: "example.test")
  let pending = try await fixture.insert(8, store: store, complete: false)
  let news = try await fixture.insert(7, store: store)
  try await store.analyze(news, result: verdict("Newsletters", importance: "high"), attention: true,
                          review: false, riskBand: .safe, smartTags: [.newsletter, .important])
  let receipt = try await fixture.insert(6, store: store, account: account2)
  try await store.analyze(receipt, result: verdict("Receipts", source: "codex"), attention: false,
                          review: false, riskBand: .safe, smartTags: [.shopping])
  let unrelated = try await fixture.insert(5, store: store, sender: "Studio <mail@unrelatedexample.test>")
  let sent = try await fixture.insert(4, store: store, folder: "Sent")
  try await store.addAnnoyanceRule(address)
  try await store.addAnnoyanceRule(company)
  try await store.addAnnoyanceRule(company)
  let reopened = try MessageStore(file: fixture.database)
  #expect(try await reopened.annoyanceRules() == [company, address])
  let arrived = try await fixture.insert(9, store: reopened, sender: "offers@example.test")
  #expect(try await reopened.page(filter: .annoyance).map(\.id) == [arrived, pending, news])
  #expect(try await reopened.page(filter: .all).map(\.id) == [receipt, unrelated, sent])
  #expect(try await reopened.page(filter: .attention).contains { $0.id == receipt })
  #expect(try await reopened.page(filter: .tag(.important)).map(\.id) == [receipt])
  #expect(try await reopened.page(filter: .tag(.newsletter)).isEmpty)
  #expect(try await reopened.message(receipt)?.smartTags == [.important, .shopping])
  #expect(try await reopened.message(news)?.smartTags == [])
  #expect(try await reopened.message(news)?.storedSmartTags == [.newsletter, .important])
  for filter: MailFilter in [.inbox, .accountInbox(fixture.account), .attention, .flagged, .review, .risk(.safe)] {
    let displayed = try await reopened.page(filter: filter, search: "studio", limit: 1)
    #expect(!displayed.contains { $0.isAnnoyanceHeld })
  }
  let matches = MailUIDMatch(validity: 1, uids: [9,8,7,5])
  #expect(try await reopened.page(filter: .folder(fixture.account, "INBOX"), limit: 1, matching: matches).map(\.id) == [unrelated])
  #expect(try await reopened.page(filter: .inbox, limit: 1, offset: 1).map(\.id) == [unrelated])
  let heldRow = try #require(try await reopened.message(news))
  #expect(try await reopened.thread(heldRow).allSatisfy(\.isAnnoyanceHeld))
  let unrelatedRow = try #require(try await reopened.message(unrelated))
  #expect(try await !reopened.thread(unrelatedRow).contains { $0.isAnnoyanceHeld })
  try await reopened.removeAnnoyanceRule(address.id)
  #expect(try await reopened.message(pending)?.isAnnoyanceHeld == true)
  try await reopened.removeAnnoyanceRule(company.id)
  #expect(try await reopened.page(filter: .annoyance).isEmpty)
  #expect(try await reopened.message(news)?.smartTags == [.newsletter, .important])
  #expect(try await reopened.message(receipt)?.smartTags == [.shopping])
  #expect(try await reopened.message(sent)?.location.folder == "Sent")
}

@Test func unsubscribeRulesUseTheActualFromHostAndLimitSharedProvidersToOneMailbox() throws {
  let company = try AnnoyanceRule.forUnsubscribe(from: "Unrelated.com <news@offers.shop.example>")
  #expect(company.kind == .domain && company.value == "offers.shop.example")
  #expect(company.matches(sender: "new@offers.shop.example"))
  #expect(!company.matches(sender: "other@shop.example"))
  #expect(try AnnoyanceRule.forUnsubscribe(from: "brand@gmail.com").kind == .sender)
  let list = try AnnoyanceRule.forUnsubscribe(from: "studio@mail.substack.com")
  #expect(list.kind == .sender && !list.matches(sender: "other@mail.substack.com"))
  #expect(try AnnoyanceRule.forUnsubscribe(from: "brand@notgmail.com").kind == .domain)
  #expect(throws: StoreError.self) { try AnnoyanceRule.forUnsubscribe(from: "one@a.com, two@b.com") }
}

@Test func unsubscribeIntentIsRecordedEvenWhenTheRuleAlreadyExists() async throws {
  let fixture = try SenderFixture()
  defer { try? FileManager.default.removeItem(at: fixture.directory) }
  let store = try MessageStore(file: fixture.database)
  let rule = try AnnoyanceRule.forUnsubscribe(from: fixture.sender)
  try await store.addAnnoyanceRule(rule)
  try await store.addAnnoyanceRule(rule, recording: JournalChange(put: "queued", bucket: "requests", key: "job"))
  let reopened = try MessageStore(file: fixture.database)
  #expect(try await reopened.annoyanceRules() == [rule])
  #expect(try await reopened.value(String.self, bucket: "requests", key: "job") == "queued")
}

@Test func unsubscribeRuleRollsBackWhenTheRequestCannotBeRecorded() async throws {
  let fixture = try SenderFixture()
  defer { try? FileManager.default.removeItem(at: fixture.directory) }
  let store = try MessageStore(file: fixture.database)
  let rule = try AnnoyanceRule.forUnsubscribe(from: fixture.sender)
  let message = try await fixture.insert(1, store: store)
  try Database(fixture.database).execute("""
    CREATE TRIGGER reject_test_request BEFORE INSERT ON documents
    WHEN NEW.bucket = 'requests' BEGIN SELECT RAISE(FAIL, 'test write failure'); END;
    """)
  let change = try JournalChange(put: "queued", bucket: "requests", key: "job")
  await #expect(throws: StoreError.self) { try await store.addAnnoyanceRule(rule, recording: change) }
  #expect(try await store.annoyanceRules().isEmpty)
  #expect(try await store.page(filter: .inbox).map(\.id) == [message])
}

@Test func sameSenderReleasesImportantAssessmentsAndWithholdsUncertainOrUnsafeOnes() async throws {
  let fixture = try SenderFixture()
  defer { try? FileManager.default.removeItem(at: fixture.directory) }
  let store = try MessageStore(file: fixture.database)
  try await store.addAnnoyanceRule(.init(kind: .sender, value: fixture.sender))
  let id = try await fixture.insert(1, store: store)
  let cases: [(Data, RiskBand?, Bool, [SmartTag], Bool)] = try [
    (verdict(importance: "high"), .safe, false, [], true),
    (verdict("Action", action: true, source: "cloud"), .safe, false, [], true),
    (verdict("Other"), .safe, false, [.delivery], true),
    (verdict("Newsletters", importance: "high", action: true), .safe, false, [], false),
    (verdict("Work", importance: "high"), .safe, false, [.newsletter], false),
    (verdict("Other"), .safe, false, [], false),
    (verdict("Receipts", importance: "low"), .safe, false, [.shopping], false),
    (verdict("Receipts", risk: "scam"), .scam, false, [], false),
    (verdict("Finance", importance: "high", risk: "spam"), .safe, false, [], false),
    (verdict(importance: "high", source: "review"), .safe, false, [], false),
    (verdict(importance: "high", retry: true), .safe, false, [], false),
    (verdict(importance: "high", complete: false), .safe, false, [], false),
    (verdict(importance: "high"), .safe, true, [], false),
    (verdict(importance: "high"), nil, false, [], false),
    (verdict(importance: "high", correction: ["attention":false,"review":false]), .safe, false, [], false),
    (verdict(importance: "high", correction: ["attention":true,"review":true]), .safe, false, [], false),
    (Data([0xFF]), .safe, false, [], false)
  ]
  for (data, band, review, tags, released) in cases {
    try await store.analyze(id, result: data, attention: true, review: review, riskBand: band, smartTags: tags)
    let row = try #require(try await store.message(id))
    #expect(row.isAnnoyanceListed)
    #expect(row.isAnnoyanceHeld == !released)
    #expect(row.smartTags.contains(.important) == released)
  }
  try await store.analyze(id, result: verdict("Action", action: true), attention: true, review: false, riskBand: .safe)
  try await store.queueAnalysis(id)
  #expect(try await store.message(id)?.isAnnoyanceHeld == true)
  #expect(try await store.nextRequestedAnalysis()?.id == id)
  try await store.relocate(id, from: .init(fixture.account,"INBOX",1,1), to: .init(fixture.account,"Archive",1,9))
  #expect(try await store.message(id)?.isAnnoyanceListed == false)
  #expect(try await store.page(filter: .folder(fixture.account,"Archive")).map(\.id) == [id])
}

@Test func versionFourUpgradeAppliesNewRulesToExistingInboxWithoutReanalysis() async throws {
  let fixture = try SenderFixture()
  defer { try? FileManager.default.removeItem(at: fixture.directory) }
  let store = try MessageStore(file: fixture.database)
  let receipt = try await fixture.insert(18, store: store)
  let assessment = try verdict("Receipts")
  try await store.analyze(receipt, result: assessment, attention: false, review: false, riskBand: .safe,
                          smartTags: [], revision: "existing-assessment")
  let waiting = try await fixture.insert(19, store: store, complete: false)
  let db = try Database(fixture.database)
  try db.execute("""
    DROP TABLE annoyance_matches;
    DROP TABLE annoyance_rules;
    PRAGMA user_version=4;
    """)
  let migrated = try MessageStore(file: fixture.database)
  #expect(try await migrated.annoyanceRules().isEmpty)
  #expect(try await migrated.page(filter: .inbox).map(\.id) == [waiting, receipt])
  try await migrated.addAnnoyanceRule(.init(kind: .domain, value: "example.test"))
  #expect(try await migrated.page(filter: .tag(.important)).map(\.id) == [receipt])
  #expect(try await migrated.page(filter: .annoyance).map(\.id) == [waiting])
  let saved = try #require(try await migrated.message(receipt))
  #expect(saved.analysis == assessment && saved.analysisRevision == "existing-assessment")
  #expect(try await migrated.body(receipt) == Data([1]))
}
