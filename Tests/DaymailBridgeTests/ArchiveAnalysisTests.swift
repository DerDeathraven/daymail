#if DEBUG
import Foundation
import MailStore
import MailTransportKit
import SQLite3
import Testing
@testable import DaymailBridge

@Test func archiveCapacityChecksPowerHeatAndSystemWideIdleTime() {
  #expect(ArchiveCapacity.assess(idleFraction: 0.4, thermal: .nominal, lowPower: false) == .available)
  for sample in [
    ArchiveCapacity.assess(idleFraction: 0.39, thermal: .nominal, lowPower: false),
    ArchiveCapacity.assess(idleFraction: 1, thermal: .serious, lowPower: false),
    ArchiveCapacity.assess(idleFraction: 1, thermal: .nominal, lowPower: true),
    ArchiveCapacity.assess(idleFraction: nil, thermal: .fair, lowPower: false)
  ] { #expect(sample != .available) }
  let first = ArchiveCapacity.Ticks(user: UInt32.max - 1, system: 30, idle: 20, nice: 0)
  let last = ArchiveCapacity.Ticks(user: 1, system: 31, idle: 26, nice: 0)
  #expect(ArchiveCapacity.idleFraction(from: first, to: last) == 0.6)
  #expect(ArchiveCapacity.idleFraction(from: last, to: last) == nil)
}

@MainActor
@Test func cachedNewsletterUpgradeUpdatesListAndReaderWithoutModel() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  func makeClient() -> MailClient {
    let c = MailClient(directory: directory)
    c.environment = FixtureCredentials().environment()
    return c
  }
  let old = makeClient()
  try await old.perform(.start)
  let account = UUID(), previousRevision = "triage-previous"
  let assessment = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Newsletters","explanation":"Arts publication","reviewReasons":[],"source":"local","processingComplete":true},"correction":{"attention":false,"review":false}}"#.utf8)
  let article = "Three artists describe how they work with natural pigments."
  func seed(_ uid: UInt32, tags: [MailSmartTag]) async throws -> String {
    let raw = Data("From: editor@studio.example\r\nList-Id: Studio <reading.studio.example>\r\n\r\n".utf8)
    let message = RemoteMessage(uid: uid, subject: "Inside the print studio", sender: "editor@studio.example",
      date: .now, text: article, raw: raw)
    let id = try await old.cache(message, in: MailLocation(account, "INBOX", 1, uid),
                                 body: true, historical: true)
    try await old.repository.analyze(id, result: assessment, attention: false, review: false,
                                     riskBand: .safe, smartTags: tags, revision: previousRevision)
    return id
  }
  let magazine = try await seed(1, tags: [])
  let corrupt = try await seed(2, tags: [.shopping])
  var db: OpaquePointer?
  try #require(sqlite3_open_v2(directory.appending(path: "Mail.sqlite").path, &db,
                               SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
  let downgrade = sqlite3_exec(db, """
    PRAGMA user_version=3;
    UPDATE bodies SET payload=X'00' WHERE id IN (SELECT id FROM messages WHERE uid=2);
    """, nil, nil, nil)
  sqlite3_close(db)
  try #require(downgrade == SQLITE_OK)

  let client = makeClient()
  try await client.perform(.start)
  #expect(!client.state.modelInstalled)
  try await client.perform(.open(magazine))
  try await client.perform(.list(.smartTag(.newsletter), query: "", more: false))
  #expect(client.state.messages.isEmpty)
  client.environment.schedulesBackgroundWork = true
  client.scheduleRiskScan()
  await client.riskScan?.value
  #expect(client.state.messages.map(\.id) == [magazine])
  #expect(client.state.selected?.smartTags == [.newsletter] && client.state.selected?.body == article)
  let saved = try await client.required(magazine)
  #expect(saved.analysis == assessment && saved.analysisRevision == previousRevision)
  #expect(saved.riskBand == .safe && !saved.attention && !saved.review && !saved.read && !saved.flagged)
  #expect(saved.location == MailLocation(account, "INBOX", 1, 1))
  #expect(try await client.required(corrupt).smartTags == [.shopping])
  #expect(try await client.repository.cachedTagBackfillBatch(limit: 1).isEmpty)
  #expect(client.state.cloudPayloads.isEmpty && client.events.isEmpty && client.transports.isEmpty)
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"] != nil))
func archiveResumesByPromptVersionAndKeepsTagsInSync() async throws {
  let cache = try #require(ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"])
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let runtime = directory.appending(path: "Intelligence")
  try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
  try FileManager.default.createSymbolicLink(at: runtime.appending(path: "Models"),
    withDestinationURL: URL(fileURLWithPath: cache).appending(path: "Models"))
  func makeClient() -> MailClient {
    let c = MailClient(directory: directory)
    c.environment = FixtureCredentials().environment()
    c.environment.archiveCapacity = { .available }
    return c
  }
  let client = makeClient()
  try await client.perform(.start)
  // Both arrival and archive work require a configured account, including after a restart.
  var settings = fixtureAccount("rules")
  try await client.storeAccount(settings)
  let account = try #require(UUID(uuidString: settings.id))
  let version = client.analysisRevision(for: settings.id)
  #expect(client.state.modelInstalled && !version.isEmpty)
  func seed(_ uid: UInt32, historical: Bool) async throws -> String {
    let message = RemoteMessage(uid: uid, subject: "Parcel redelivery",
      sender: "Hermes Paketversand <sender@unrelated.example.jp>", date: Date(timeIntervalSince1970: Double(uid)),
      text: "Please arrange redelivery at https://is.gd/example.")
    return try await client.cache(message, in: MailLocation(account, "INBOX", 1, uid), body: true, historical: historical)
  }
  let legacy = try await seed(1, historical: false)
  let old = try await seed(2, historical: true)
  let fresh = try await seed(3, historical: false)
  let stored = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Work","explanation":"Prior assessment","reviewReasons":[],"source":"local","processingComplete":true},"correction":{"attention":false,"review":false}}"#.utf8)
  try await client.repository.analyze(legacy, result: stored, attention: false, review: false,
                                     riskBand: .safe, smartTags: [.shopping], revision: "triage-old")
  client.environment.archiveCapacity = { .paused("CPU busy") }
  await client.processAnalysis(archiveLimit: 1)
  #expect(try await client.required(fresh).analysisRevision == version)
  #expect(try await client.required(legacy).analysisRevision == "triage-old")
  #expect(try await client.required(old).analysisRevision == nil)
  #expect(client.state.archiveAnalysisStatus == "CPU busy")

  // An explicit retry is a foreground request even when automatic history is paused.
  try await client.perform(.retryAnalysis(old))
  #expect(try await client.required(old).analysisRevision == version)
  let another = try await seed(4, historical: true)
  let restarted = makeClient()
  try await restarted.perform(.start)
  await restarted.processAnalysis(archiveLimit: 1)
  let pending = try await restarted.repository.archiveCandidates(currentRevision: version, limit: 6)
  #expect(pending.count == 1)
  await restarted.processAnalysis(archiveLimit: 1)
  let updated = try await restarted.required(legacy)
  #expect(updated.analysisRevision == version && updated.riskBand == .scam && updated.smartTags.isEmpty)
  #expect(!updated.attention && !updated.review && !updated.flagged && !updated.read)
  #expect(try await restarted.required(another).analysisRevision == version)
  #expect(try await restarted.repository.archiveCandidates(currentRevision: version, limit: 6).isEmpty)
  #expect(restarted.events.isEmpty && restarted.state.cloudPayloads.isEmpty)
  try await restarted.perform(.list(.smartTag(.shopping), query: "", more: false))
  #expect(restarted.state.messages.isEmpty)

  let order = RemoteMessage(uid: 5, subject: "Order confirmation",
    sender: "Workshop <orders@example.org>", date: Date(),
    text: "Thank you for your purchase. Your order has shipped. Your parcel is in transit.")
  let orderID = try await restarted.cache(order, in: MailLocation(account, "Archive", 1, 5),
                                         body: true, historical: true)
  let ordinary = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"high","actionNeeded":true,"category":"Receipts","explanation":"Order confirmed","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
  try await restarted.repository.analyze(orderID, result: ordinary, attention: true, review: false,
                                        riskBand: .safe, smartTags: [], revision: version)
  // Restore eligibility after a folder-role change to exercise the local tag-only path.
  try await restarted.repository.setArchiveExcluded(true, account: account, folder: "Archive")
  try await restarted.repository.setArchiveExcluded(false, account: account, folder: "Archive")
  await restarted.processAnalysis(archiveLimit: 1)
  try await restarted.perform(.list(.smartTag(.delivery), query: "order", more: false))
  let shown = try #require(restarted.state.messages.first)
  #expect(shown.id == orderID && Set(shown.smartTags) == [.important, .shopping, .delivery])
  #expect(try await restarted.required(orderID).analysis == ordinary)

  // A prior result with unreadable bytes must not occupy the front of every batch.
  let broken = try await seed(6, historical: true)
  try await restarted.repository.analyze(broken, result: Data("invalid".utf8), attention: false,
    review: false, riskBand: nil, smartTags: [], revision: version)
  try await restarted.repository.setArchiveExcluded(true, account: account, folder: "INBOX")
  try await restarted.repository.setArchiveExcluded(false, account: account, folder: "INBOX")
  await restarted.processAnalysis(archiveLimit: 6)
  #expect(try await restarted.required(broken).riskBand == .scam)
  #expect(try await restarted.repository.archiveCandidates(currentRevision: version, limit: 6).isEmpty)

  let digest = RemoteMessage(uid: 7, subject: "Weekly library reading digest",
    sender: "reading@example.org", date: Date(),
    text: "This week's library newsletter features profiles of three local authors and a look at how maps were printed in the nineteenth century. This is the regular reading roundup for subscribers.")
  let digestID = try await restarted.cache(digest, in: MailLocation(account, "INBOX", 1, 7),
                                           body: true, historical: false)
  try await restarted.repository.queueAnalysis(digestID)
  let recovered = makeClient()
  try await recovered.perform(.start)
  settings.automation = true
  recovered.accounts[settings.id] = AccountMailbox(settings: settings, folders: ["INBOX", "Reading"])
  var rule = FilingRule()
  rule.accountID = settings.id
  rule.sender = digest.sender
  rule.exactSubject = digest.subject
  rule.destination = "Reading"
  rule.enabled = true
  recovered.state.rules = [rule]
  recovered.environment.archiveCapacity = { .paused("CPU busy") }
  await recovered.processAnalysis()
  let newsletter = try await recovered.required(digestID)
  #expect(newsletter.smartTags == [.newsletter] && newsletter.analysisRevision == version)
  #expect(newsletter.location.folder == "INBOX" && recovered.events.isEmpty)

  // The same ordinary newsletter with no owner-provided folder should stay in the Inbox quietly.
  recovered.state.rules = []
  var freshDigest = digest
  freshDigest.uid = 8
  let freshDigestID = try await recovered.cache(freshDigest, in: MailLocation(account, "INBOX", 1, 8),
                                                body: true, historical: false)
  await recovered.processAnalysis()
  let checked = try await recovered.required(freshDigestID)
  #expect(recovered.assessment(checked).result?.hasOnlyRoutineFilingHold == true)
  #expect(!checked.attention && !checked.review && checked.riskBand == .safe)
  #expect(checked.smartTags == [.newsletter] && checked.location.folder == "INBOX")
  #expect(recovered.events.isEmpty && recovered.state.cloudPayloads.isEmpty)
}
#endif
