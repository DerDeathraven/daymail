import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge
@testable import MailIntelligence

private actor DotSummaryModel: LocalInference {
  func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
    #"{"text":"The interviewer asks to confirm the interview. PRIVATE_CANARY","references":[1],"uncertain":false}"#
  }
}

private func runDotAdapter(_ key: String, cursor: String, expected: String, root: URL) async throws {
  guard let python = ProcessInfo.processInfo.environment["DAYMAIL_TEST_PYTHON"] else { return }
  let probe = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "AssistantAccessTests/adapter_probe.py")
  let status = try await Task.detached {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: python)
    process.arguments = ["-B",probe.path,expected,cursor]
    process.currentDirectoryURL = root
    process.environment = ["HOME":root.path, "DAYMAIL_ACCESS":key, "PATH":"/usr/bin:/bin",
      "DAYMAIL_TEST_CODEX":ProcessInfo.processInfo.environment["DAYMAIL_TEST_CODEX"] ?? ""]
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }.value
  #expect(status == 0)
}

@MainActor @Test
func dotLocalBriefAndOwnerReviewedDraft() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  try await client.perform(.start)
  #expect(client.dotListener == nil)
  var settings = AccountSettings()
  settings.mode = .local
  settings.address = "owner@example.test"
  try await client.storeAccount(settings)
  client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "Test"),
    embedded: EmbeddedModel(directory: directory), local: DotSummaryModel(), cloud: OpenAIAnalysis())
  let account = try #require(UUID(uuidString: settings.id))
  let feed = try await client.grantDotFeed(accountID: settings.id, exclusive: true)
  let grant = try #require(client.dotGrants[settings.id])
  let start = try await client.repository.dotChanges(grant: grant, revision: settings.analysisRevision,
                                                      cursor: nil, limit: 25).nextCursor
  try await client.repository.beginDotInventory(grant: grant, folder: "INBOX", validity: 9, highUID: 0)
  let deadline = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
  let mail = RemoteMessage(uid: 1, subject: "PRIVATE_CANARY", sender: "applicant@example.test",
    date: Date(), messageID: "<one@example.test>", text: "Confirm the interview by \(deadline).")
  let anchor = try await client.cache(mail, in: MailLocation(account, "INBOX", 9, 1),
                                     body: true, historical: false, freshInboxInventory: true)
  let raw = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"high","actionNeeded":true,"category":"Action","explanation":"Private","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
  let row = try await client.required(anchor)
  let saved = try await client.repository.finishAnalysis(row, result: raw, attention: true, review: false,
    riskBand: .safe, smartTags: [], revision: settings.analysisRevision, archive: false)
  #expect(saved)
  let job = try #require(try await client.repository.nextMailSummary(now: .now, cachedOnly: true))
  try await client.processMailSummary(job)
  func request(_ access: String, _ tool: String, _ args: [String: Any]) async throws -> [String: Any] {
    let parts = access.components(separatedBy: ".")
    let data = try JSONSerialization.data(withJSONObject: ["key":parts[2],"tool":tool,"arguments":args])
    let output = await client.dotRequest(data)
    #expect(!String(decoding: output, as: UTF8.self).contains("PRIVATE_CANARY"))
    return try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
  }
  let list = "daymail_list_changes", lookup = "daymail_get_thread_brief", draft = "daymail_propose_draft"
  let partial = try await request(feed, list, ["cursor":start])
  #expect(partial["coverage"] as? String == "partial" && partial["alert_owner"] as? Bool == false)
  client.dotChecks[settings.id] = ["inbox": .now,"sent": .now]
  let page = try await request(feed, list, ["cursor":start])
  #expect(page["alert_owner"] as? Bool == true)
  let item = try #require((page["changes"] as? [[String:Any]])?.first)
  let ref = try #require(item["thread_ref"] as? String)
  #expect(item["label"] as? String == "Interview")
  let rating = try #require(item["rating"] as? [String:Any])
  #expect(rating["deadline"] as? String == deadline)
  #expect(try await request(feed, list, ["account":"other"])["error"] != nil)
  #expect(try await request(feed, lookup, ["thread_ref":ref])["error"] != nil)
  try await runDotAdapter(feed, cursor: start, expected: "feed", root: directory)
  #expect(client.state.selected == nil && client.transports.isEmpty)
  client.configureAlerts(mode: { .all }, deliver: { _ in Issue.record("Unexpected native alert") })
  let duplicate = try await request(feed, list, ["cursor":start])
  #expect(duplicate["alert_owner"] as? Bool == false)
  try await client.perform(.open(anchor))
  await #expect(throws: AssistantAccessIssue.invalidAudience) {
    try await client.grantDotSelection(anchor: anchor, draftAudience: " ")
  }
  let brief = try await client.grantDotSelection(anchor: anchor)
  #expect(try await request(brief, lookup, ["thread_ref":ref])["brief"] != nil)
  #expect(try await request(brief, lookup, ["thread_ref":"other"])["error"] != nil)
  try await runDotAdapter(brief, cursor: start, expected: "brief", root: directory)
  let write = try await client.grantDotSelection(anchor: anchor, draftAudience: "Recruiting")
  let proposal = ["thread_ref":ref, "text":"I can attend.", "request_id":"60000000-0000-4000-8000-000000000001"]
  try await runDotAdapter(write, cursor: start, expected: "draft", root: directory)
  #expect(try await request(brief, lookup, ["thread_ref":ref])["error"] != nil)
  #expect(try await request(write, list, [:])["error"] != nil)
  #expect(try await request(write, draft, proposal)["status"] as? String == "awaiting_owner_review")
  #expect(try await request(write, draft, proposal)["status"] as? String == "awaiting_owner_review")
  let pending = try #require(client.dotAccess.pending)
  #expect(client.dotAccess.saved.isEmpty)
  try await client.approveDotDraft(pending)
  #expect(try await request(write, draft, proposal)["error"] != nil)
  #expect(client.dotAccess.saved == [pending])
  #expect(try await client.repository.values(ComposeDraft.self, bucket: "draft").isEmpty)
  #expect(client.entries.isEmpty && client.transports.isEmpty)
  let second = try await client.grantDotSelection(anchor: anchor, draftAudience: "Recruiting")
  _ = try await request(second, draft, proposal)
  let stale = try #require(client.dotAccess.pending)
  try await client.repository.queueAnalysis(anchor)
  await #expect(throws: AssistantAccessIssue.brief(.pending)) {
    try await client.grantDotSelection(anchor: anchor)
  }
  #expect(try await request(second, draft, proposal)["error"] as? String == "unavailable")
  await #expect(throws: DotError.unavailable) { try await client.approveDotDraft(stale) }
  try await client.revokeDotAccess(accountID: settings.id)
  #expect(client.dotAccess.pending == nil && client.dotListener == nil)
  #expect(try await request(feed, list, ["cursor":start])["error"] != nil)
  try await runDotAdapter(feed, cursor: start, expected: "offline", root: directory)
  try await client.discardLocalDotDraft(pending.id)
  #expect(client.dotAccess.saved.isEmpty)
  let replacement = try await client.grantDotFeed(accountID: settings.id, exclusive: false)
  settings.address = "different@example.test"
  try await client.storeAccount(settings)
  #expect(client.dotListener == nil && client.dotAccess.accounts.isEmpty)
  #expect(try await request(replacement, list, [:])["error"] != nil)
}

@MainActor @Test
func dotAccountApprovalSeparatesNotificationConflictsFromMessageEligibility() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  var account = AccountSettings()
  account.address = "owner@example.test"
  await #expect(throws: AssistantAccessIssue.starting) {
    try await client.grantDotFeed(accountID: account.id, exclusive: false)
  }
  try await client.perform(.start)
  try await client.storeAccount(account)
  client.configureAlerts(mode: { .all }, deliver: { _ in Issue.record("Unexpected native alert") })
  await #expect(throws: AssistantAccessIssue.notificationsEnabled) {
    try await client.grantDotFeed(accountID: account.id, exclusive: true)
  }
  #expect(client.dotListener == nil && client.dotGrants.isEmpty)
  let id = try #require(UUID(uuidString: account.id))
  let message = RemoteMessage(uid: 1, subject: "Existing mail", sender: "test@example.test",
                              date: .now, messageID: "<old@example.test>", text: "Synthetic body")
  let anchor = try await client.cache(message, in: MailLocation(id, "INBOX", 9, 1),
                                      body: true, historical: true)
  try await client.perform(.open(anchor))
  _ = try await client.grantDotFeed(accountID: account.id, exclusive: false)
  await #expect(throws: AssistantAccessIssue.brief(.notEnrolled)) {
    try await client.grantDotSelection(anchor: anchor)
  }
  #expect(client.dotSession == nil && client.alertMode() == .all && client.transports.isEmpty)
  try await client.revokeDotAccess(accountID: account.id)
}
