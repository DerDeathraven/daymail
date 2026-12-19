#if DEBUG
import Foundation
import MailStore
import MailTransportKit
import SQLite3
import Testing
@testable import DaymailBridge

@MainActor
@Test func upgradeResolvesOnlyCompletedRoutineFilingHolds() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  try await client.perform(.start)
  let account = UUID(), revision = "triage-test"
  let hold = "This routine classification needs review before filing."
  let uncertain = "The model could not make a confident assessment."
  func seed(_ uid: UInt32, reasons: [String], attentionOverride: Bool? = nil, reviewOverride: Bool = false,
            body: String = "Our weekly news.", bodyIssue: String? = nil, replyTo: [String] = []) async throws -> String {
    let message = RemoteMessage(uid: uid, subject: "Library digest", sender: "reading@example.org",
      replyTo: replyTo, date: Date(), text: body, bodyIssue: bodyIssue)
    let id = try await client.cache(message, in: MailLocation(account, "INBOX", 1, uid),
                                    body: true, historical: true)
    var assessment: [String: Any] = ["result": ["version": 1, "risk": "ordinary", "importance": "low",
      "actionNeeded": false, "category": "Newsletters", "explanation": "Weekly library news.",
      "reviewReasons": reasons, "source": "local", "processingComplete": true] as [String: Any]]
    if let attentionOverride {
      assessment["correction"] = ["attention": attentionOverride, "review": reviewOverride]
    }
    let bytes = try JSONSerialization.data(withJSONObject: assessment)
    try await client.repository.analyze(id, result: bytes, attention: attentionOverride ?? !reasons.isEmpty,
      review: attentionOverride == nil ? !reasons.isEmpty : reviewOverride,
      riskBand: reasons.isEmpty ? .safe : nil, smartTags: [], revision: revision)
    return id
  }
  let digest = try await seed(1, reasons: [hold])
  let extra = try await seed(2, reasons: [hold, uncertain])
  let owner = try await seed(3, reasons: [hold], attentionOverride: false, reviewOverride: true)
  let attention = try await seed(4, reasons: [hold], attentionOverride: true)
  let incomplete = try await seed(5, reasons: [hold], bodyIssue: "Body truncated")
  let mismatch = try await seed(6, reasons: [hold], replyTo: ["other@unrelated.example"])
  let pending = try await seed(7, reasons: [hold])
  try await client.repository.queueAnalysis(pending)
  let payment = "Ihre Bank hat die Lastschrift zurückgegeben. Bitte klären Sie das bis morgen."
  let heldPayment = try await seed(8, reasons: [hold], body: payment)
  let clearedPayment = try await seed(9, reasons: [], body: payment)
  let brokenBody = try await seed(10, reasons: [hold])
  let before = try await client.required(digest)
  let bytes = try #require(before.analysis)
  try await client.repository.analyze(digest, result: bytes, attention: true, review: true,
    riskBand: nil, smartTags: [.newsletter], revision: revision)
  var db: OpaquePointer?
  try #require(sqlite3_open_v2(directory.appending(path: "Mail.sqlite").path, &db,
                               SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
  let reset = sqlite3_exec(db, """
    UPDATE messages SET risk_policy_version=2;
    UPDATE bodies SET payload=x'02' WHERE id IN (SELECT id FROM messages WHERE uid=10);
    """, nil, nil, nil)
  sqlite3_close(db)
  try #require(reset == SQLITE_OK)

  try await client.perform(.open(digest))
  let opened = try #require(client.state.selected)
  #expect(opened.riskBand == .safe && !opened.requiresReview && !opened.needsAttention)
  #expect(opened.explanation == "Weekly library news." && opened.smartTags == [.newsletter])
  try await client.backfillCachedRisk()
  let after = try await client.required(digest)
  #expect(after.analysis == bytes && after.analysisRevision == revision && !after.needsTagBackfill)
  #expect(after.location == before.location && !after.read && !after.flagged)
  try await client.perform(.list(.review, query: "", more: false))
  #expect(Set(client.state.messages.map(\.id)) == [extra, owner, incomplete, mismatch, pending,
                                                heldPayment, clearedPayment, brokenBody])
  #expect(client.item(try await client.required(extra)).explanation.contains(uncertain))
  #expect(try await !client.required(owner).attention)
  #expect(try await client.required(attention).attention)
  #expect(try await client.required(pending).analysisRequested)
  for id in [heldPayment, clearedPayment, incomplete, mismatch, brokenBody] {
    let row = try await client.required(id)
    let result = try #require(client.assessment(row).result)
    #expect(result.reviewReasons.contains { $0 != hold })
    #expect(row.attention && row.review && row.riskBand == nil && row.smartTags.isEmpty)
    try await client.applyCorrection(Correction(attention: false, review: false), to: id)
    #expect(try await client.required(id).riskBand == nil)
  }
  try await client.perform(.list(.safeMail, query: "", more: false))
  #expect(Set(client.state.messages.map(\.id)) == [digest, attention])
  #expect(try await client.repository.riskBackfillBatch(limit: 1).isEmpty)
  #expect(client.events.isEmpty && client.state.cloudPayloads.isEmpty)
}

@MainActor
@Test func freshAndCachedImpersonationUseTheSameRiskFilters() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  try await client.perform(.start)
  let account = UUID(), other = UUID()
  func mail(_ uid: UInt32, _ sender: String, _ body: String) -> RemoteMessage {
    RemoteMessage(uid: uid, subject: "Delivery update", sender: sender, date: Date(), text: body)
  }
  let address = "dispatch@unrelated.example.jp"
  let sender = "Hermes Paketversand <" + address + ">"
  let request = "Your package could not be delivered. Visit our website to arrange redelivery."
  var red = mail(1, sender, request)
  red.htmlBody = #"<a href="https://is.gd/example">Delivery options</a>"#
  let redID = try await client.cache(red, in: MailLocation(account, "INBOX", 1, 1),
                                     body: true, historical: false)
  let amber = mail(2, sender, "Your parcel has arrived.")
  let amberID = try await client.cache(amber, in: MailLocation(other, "Archive", 1, 2),
                                       body: true, historical: true)
  let neutral = mail(3, "Yuki <yuki@studio.example.jp>", "The drawings are attached to the board.")
  let neutralID = try await client.cache(neutral, in: MailLocation(other, "INBOX", 1, 3),
                                         body: true, historical: false)

  // Simulate records left by the former version after the store's schema migration.
  let ordinary = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"low","actionNeeded":false,"category":"Work","explanation":"Standard delivery notice.","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
  var old = red
  old.uid = 4
  old.sender = address
  old.raw = Data(("From: " + sender + "\r\nSubject: Delivery update\r\n\r\n" + request).utf8)
  let oldID = try await client.cache(old, in: MailLocation(account, "INBOX", 1, 4),
                                     body: true, historical: true)
  try await client.repository.analyze(oldID, result: ordinary, attention: false, review: false, riskBand: nil)
  let safeID = try await client.cache(mail(5, "reading@example.org", "Book club meets Monday."),
                                      in: MailLocation(account, "Archive", 1, 5), body: true, historical: true)
  try await client.repository.analyze(safeID, result: ordinary, attention: false, review: false, riskBand: nil)
  var db: OpaquePointer?
  try #require(sqlite3_open_v2(directory.appending(path: "Mail.sqlite").path, &db,
                               SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
  let reset = sqlite3_exec(db, "UPDATE messages SET risk_policy_version=0,risk_band=NULL", nil, nil, nil)
  sqlite3_close(db)
  try #require(reset == SQLITE_OK)
  try await client.backfillCachedRisk()
  func ids(_ scope: MailScope, search: String = "") async throws -> Set<String> {
    try await client.perform(.list(scope, query: search, more: false))
    return Set(client.state.messages.map(\.id))
  }
  #expect(try await ids(.scamMail) == [redID, oldID])
  #expect(try await ids(.suspiciousMail) == [amberID])
  #expect(try await ids(.safeMail) == [safeID])
  #expect(try await ids(.all) == [redID, amberID, neutralID, oldID, safeID])
  #expect(try await ids(.scamMail, search: "Delivery") == [redID, oldID])
  try await client.perform(.open(oldID))
  let item = try #require(client.state.selected)
  #expect(item.explanation.contains("unrelated.example.jp"))
  #expect(!item.explanation.contains("Standard delivery"))
  #expect(item.requiresReview && !item.isFlagged && !item.isRead)
  #expect(client.state.cloudPayloads.isEmpty && client.events.isEmpty)
  try await client.perform(.correct(oldID, attention: false, review: false))
  #expect(try await ids(.scamMail).contains(oldID))
  #expect(try await client.required(oldID).review == false)
  #expect(try await client.repository.riskBackfillBatch(limit: 1).isEmpty)
}

@MainActor
@Test func previouslySafeSurveyIsRecheckedFromCachedHTMLOnOpenAndInBackground() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  func makeClient() -> MailClient {
    let c = MailClient(directory: directory)
    c.environment = FixtureCredentials().environment()
    return c
  }
  let original = makeClient()
  try await original.perform(.start)
  let account = UUID(), previous = "triage-v2-synthetic"
  let invitation = "An unserer Umfrage teilnehmen und einen Gutschein gewinnen."
  let html = """
    <p>Nordstern</p><a href="https://forms.example.org/start">\(invitation)</a>
    <a href="#">Impressum</a> | <a href="#">Datenschutz</a> | <a href="#">Abmelden</a>
    """
  let old = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Personal","explanation":"Routine promotion.","reviewReasons":["This routine classification needs review before filing."],"source":"local","processingComplete":true},"correction":{"attention":false,"review":false}}"#.utf8)
  func seed(_ uid: UInt32, from: String, expected: RiskBand?) async throws -> String {
    let mail = RemoteMessage(uid: uid, subject: "Bonus", sender: "Nordstern Vorteilsclub <\(from)>",
                             date: Date(), text: invitation, htmlBody: html)
    let id = try await original.cache(mail, in: MailLocation(account, "INBOX", 1, uid),
                                      body: true, historical: true)
    #expect(try await original.required(id).riskBand == expected)
    try await original.repository.analyze(id, result: old, attention: false, review: false, riskBand: .safe,
                                          smartTags: [.newsletter], revision: previous)
    return id
  }
  let opened = try await seed(1, from: "123456789012ab@campus.example.net", expected: .scam)
  let scanned = try await seed(2, from: "survey@campus.example.net", expected: .scam)
  let aligned = try await seed(3, from: "survey@mail.nordstern.de", expected: nil)
  var db: OpaquePointer?
  try #require(sqlite3_open_v2(directory.appending(path: "Mail.sqlite").path, &db,
                               SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
  let reset = sqlite3_exec(db, "UPDATE messages SET risk_policy_version=3", nil, nil, nil)
  sqlite3_close(db)
  try #require(reset == SQLITE_OK)

  let client = makeClient()
  try await client.perform(.start)
  #expect(!client.state.modelInstalled)
  #expect(try await client.repository.page(filter: .risk(.safe)).isEmpty)
  try await client.perform(.open(opened))
  let selected = try #require(client.state.selected)
  #expect(selected.riskBand == .scam && selected.smartTags.isEmpty)
  #expect(selected.explanation.contains("unsubscribe") && selected.explanation.contains("digits"))
  #expect(!selected.explanation.contains("Routine promotion"))
  #expect(try await client.required(scanned).needsRiskBackfill)
  try await client.backfillCachedRisk()
  #expect(try await client.repository.page(filter: .risk(.safe)).map(\.id) == [aligned])
  #expect(try await client.repository.page(filter: .tag(.newsletter)).map(\.id) == [aligned])
  #expect(try await client.required(aligned).analysis == old)
  for id in [opened, scanned] {
    let row = try await client.required(id)
    #expect(row.riskBand == .scam && !row.needsRiskBackfill && row.smartTags.isEmpty)
    #expect(row.analysisRevision == previous && client.assessment(row).correction?.review == false)
    #expect(!row.read && !row.flagged && !row.review && !row.attention && row.location.folder == "INBOX")
  }
  #expect(client.events.isEmpty && client.state.cloudPayloads.isEmpty && client.transports.isEmpty)
}

@MainActor
@Test func previouslySafeBillingImpersonationLeavesSafeAndTaggedViewsOnUpgrade() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  func makeClient() -> MailClient {
    let c = MailClient(directory: directory)
    c.environment = FixtureCredentials().environment()
    return c
  }
  let client = makeClient()
  try await client.perform(.start)
  let account = UUID()
  let ordinary = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":true,"category":"Shopping","explanation":"Routine payment update.","reviewReasons":[],"source":"local","processingComplete":true},"correction":{"attention":false,"review":false}}"#.utf8)
  func seed(_ message: RemoteMessage) async throws -> String {
    try await client.cache(message, in: MailLocation(account, "INBOX", 1, message.uid), body: true, historical: true)
  }
  let sender = "Spotify notices.billing123@unrelated.example>"
  let subject = "Update your payment method"
  let request = "Please update your payment information to keep your Spotify Premium benefits."
  let body = "Spotify\nPayment reminder\n" + request
  let html = "<h1>Spotify</h1><p>Payment reminder</p><p>" + request + "</p>"
  let raw = Data(("From: " + sender + "\r\nSubject: " + subject + "\r\nContent-Type: text/html\r\n\r\n" + html).utf8)
  let opened = try await seed(RemoteMessage(uid: 1, subject: subject, sender: sender, date: Date(),
                                            text: body, htmlBody: html, raw: raw))
  let scanned = try await seed(RemoteMessage(uid: 2, subject: subject,
    sender: "Spotify Billing <payments@unrelated.example>", date: Date(), text: body))
  let purchase = try await seed(RemoteMessage(uid: 3, subject: "Order confirmation",
    sender: "Shop <shop@merchant.example>", date: Date(), text: "Your order has shipped."))
  #expect(try await client.required(opened).riskBand == .scam)
  #expect(try await client.required(scanned).riskBand == .scam)
  for id in [opened, scanned, purchase] {
    try await client.repository.analyze(id, result: ordinary, attention: false, review: false, riskBand: .safe,
                                        smartTags: [.shopping], revision: "triage-v1-test")
  }
  var db: OpaquePointer?
  try #require(sqlite3_open_v2(directory.appending(path: "Mail.sqlite").path, &db,
                               SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
  let reset = sqlite3_exec(db, "UPDATE messages SET risk_policy_version=1", nil, nil, nil)
  sqlite3_close(db)
  try #require(reset == SQLITE_OK)

  let updated = makeClient()
  try await updated.perform(.start)
  func ids(_ scope: MailScope) async throws -> Set<String> {
    try await updated.perform(.list(scope, query: "", more: false))
    return Set(updated.state.messages.map(\.id))
  }
  // The background scan hasn't started in this fixture. Old positive labels are withheld immediately.
  #expect(try await ids(.all) == [opened, scanned, purchase])
  #expect(updated.state.messages.allSatisfy { $0.riskBand == nil && $0.smartTags.isEmpty })
  #expect(try await ids(.safeMail).isEmpty)
  #expect(try await ids(.smartTag(.shopping)).isEmpty)
  try await updated.perform(.open(opened))
  let selected = try #require(updated.state.selected)
  #expect(selected.riskBand == .scam && selected.smartTags.isEmpty)
  #expect(selected.explanation.contains("unrelated.example") && !selected.explanation.contains("Routine payment"))
  #expect(!selected.needsAttention && !selected.requiresReview && !selected.isRead && !selected.isFlagged)

  try await updated.backfillCachedRisk()
  #expect(try await ids(.scamMail) == [opened, scanned])
  #expect(try await ids(.safeMail) == [purchase])
  #expect(try await ids(.smartTag(.shopping)) == [purchase])
  #expect(try await updated.required(scanned).analysisRevision == "triage-v1-test")
  #expect(try await updated.repository.riskBackfillBatch(limit: 1).isEmpty)
  #expect(updated.events.isEmpty && updated.state.cloudPayloads.isEmpty)
  let restarted = makeClient()
  try await restarted.perform(.start)
  let persisted = try await restarted.required(scanned)
  #expect(persisted.riskBand == .scam && persisted.location == MailLocation(account, "INBOX", 1, 2))
  #expect(!persisted.review && !persisted.attention && !persisted.needsRiskBackfill)
}
#endif
