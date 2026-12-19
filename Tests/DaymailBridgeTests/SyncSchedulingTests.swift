import Combine
import Foundation
import MailStore
import SQLite3
import Testing
@testable import DaymailBridge
@testable import MailTransportKit

private actor SyncMailboxes {
  private var largeCount: UInt32 = 150
  private var pauseLargeInbox = true
  private var refuseProvider = false
  private(set) var waitingOnInbox = false
  private(set) var providerChecks = [String: Int]()
  private(set) var visited = [String: Set<String>]()

  func resumeLargeInbox() { pauseLargeInbox = false }
  func addArrival() { largeCount += 1 }
  func failProvider(_ enabled: Bool) { refuseProvider = enabled }
  func takeVisits(_ account: String) -> Set<String> { visited.removeValue(forKey: account) ?? [] }

  func execute(_ request: AppleMailRequest) async throws -> Data {
    let account = try #require(request.accountID)
    let folder = request.folder ?? ""
    let limit: UInt32 = folder == "INBOX" ? (account == "large" ? largeCount : 1) : 0
    func reply(_ value: Any) throws -> Data {
      try JSONSerialization.data(withJSONObject: ["ok": true, "value": value])
    }
    switch request.op {
    case "checkForNewMail":
      providerChecks[account, default: 0] += 1
      if refuseProvider { return Data(#"{"ok":false,"code":"denied"}"#.utf8) }
      return try reply(true)
    case "folders":
      return try reply([["name": "INBOX", "role": "inbox"],
                        ["name": "A", "role": "sent"], ["name": "B"], ["name": "C"], ["name": "D"]])
    case "inventory":
      visited[account, default: []].insert(folder)
      if account == "large", folder == "INBOX", pauseLargeInbox {
        waitingOnInbox = true
        let deadline = ContinuousClock.now + .seconds(8)
        while pauseLargeInbox && ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(5))
        }
        waitingOnInbox = false
      }
      return try reply(limit > 0 ? Array(1...limit) : [])
    case "fetch":
      let ids = (request.uids ?? []).filter { $0 > 0 && $0 <= limit }
      let rows: [[String: Any]] = ids.map { uid in
        let messageID = "\(account)-\(uid)@example.org"
        var fields: [String: Any] = ["uid": uid, "subject": "Message \(uid)", "sender": "owner@example.org",
          "messageID": messageID, "timestamp": uid > 150 ? 2_000_000_000 : 1_700_000_000 + Int(uid),
          "read": false, "flagged": false]
        if request.body == true {
          fields["source"] = "Message-ID: <\(messageID)>\r\nFrom: owner@example.org\r\nSubject: Message \(uid)\r\n\r\nSynthetic body."
        }
        return fields
      }
      return try reply(rows)
    default:
      Issue.record("Unexpected mailbox operation \(request.op)")
      throw AppleMailAutomationError.unsupported
    }
  }
}

@MainActor private func syncTestClient(directory: URL, mail: SyncMailboxes) -> MailClient {
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  client.environment.makeAppleMailTransport = { id, address in
    AppleMailTransport(accountID: id, address: address) { request in try await mail.execute(request) }
  }
  return client
}

@MainActor private func linkedFixture(_ id: String, client: MailClient) async throws -> AccountSettings {
  var account = AccountSettings()
  account.name = id
  account.address = id + "@example.org"
  account.appleMailAccountID = id
  try await client.storeAccount(account)
  return account
}

@MainActor @Test
func everyInboxPublishesDuringCatchupAndResumesFromItsStoredBaseline() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let mail = SyncMailboxes()
  let client = syncTestClient(directory: directory, mail: mail)
  try await client.perform(.start)
  let large = try await linkedFixture("large", client: client)
  let small = try await linkedFixture("small", client: client)
  try await client.perform(.list(.inbox, query: "", more: false))
  let sync = Task { await client.backgroundSync() }
  let deadline = ContinuousClock.now + .seconds(4)
  while ContinuousClock.now < deadline && client.state.accountSync[small.id]?.lastInboxCheck == nil {
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(client.state.messages.contains { $0.accountID == small.id })
  #expect(client.state.busy && client.state.accountSync[large.id]?.lastInboxCheck == nil)
  #expect(await mail.waitingOnInbox)
  #expect(await mail.visited["small"] == ["INBOX"])
  await mail.resumeLargeInbox()
  await sync.value
  let uuid = try #require(UUID(uuidString: large.id))
  let first = try await client.repository.page(filter: .account(uuid), limit: 500)
  #expect(!first.isEmpty && first.count < 150 && first.allSatisfy(\.historical))
  #expect(client.state.accountSync[large.id]?.remainingInboxHeaders == 150 - first.count)
  #expect(await mail.providerChecks == ["large": 1, "small": 1])

  await client.backgroundSync()
  #expect(await mail.providerChecks == ["large": 1, "small": 1])
  #expect(await mail.visited["large"] == ["INBOX", "A", "B", "C", "D"])
  let restarted = syncTestClient(directory: directory, mail: mail)
  try await restarted.perform(.start)
  #expect(restarted.state.accountSync[large.id]?.lastInboxCheck != nil)
  await mail.addArrival()
  try await restarted.perform(.synchronize)
  let finished = try await restarted.repository.page(filter: .account(uuid), limit: 500)
  #expect(finished.count == 151 && finished.filter { !$0.historical }.map(\.location.uid) == [151])
  #expect(restarted.state.accountSync[large.id]?.remainingInboxHeaders == 0)
  #expect(restarted.syncIssues.isEmpty && !restarted.state.busy && restarted.state.syncProgress == nil)
}

@MainActor @Test
func manualRefreshDuringPollingChecksProviderAgainAndKeepsCachedInboxOnProviderError() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let mail = SyncMailboxes()
  let client = syncTestClient(directory: directory, mail: mail)
  try await client.perform(.start)
  let large = try await linkedFixture("large", client: client)
  let automatic = Task { await client.backgroundSync() }
  let deadline = ContinuousClock.now + .seconds(4)
  while ContinuousClock.now < deadline {
    if await mail.waitingOnInbox { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  let manual = Task { try await client.perform(.synchronize) }
  while ContinuousClock.now < deadline && !client.manualSyncRequested {
    try await Task.sleep(for: .milliseconds(5))
  }
  #expect(client.manualSyncRequested)
  await mail.failProvider(true)
  await mail.resumeLargeInbox()
  await automatic.value
  try await manual.value
  #expect(await mail.providerChecks["large"] == 2)
  #expect(client.state.accountSync[large.id]?.issue != nil)
  #expect(client.state.accountSync[large.id]?.lastInboxCheck != nil)
  #expect((client.state.accountSync[large.id]?.remainingInboxHeaders ?? 150) < 86)
  await mail.failProvider(false)
  try await client.perform(.synchronize)
  #expect(await mail.providerChecks["large"] == 3)
  #expect(client.state.accountSync[large.id]?.issue == nil && client.syncIssues.isEmpty)
  let log = try await client.recentDiagnostics()
  #expect(log.contains { $0.event == "Sync issue" && $0.level == "Error" && $0.detail.contains("Allow Daymail to control Mail") })
  #expect(log.contains { $0.event == "Sync recovered" && $0.detail.contains("check") })
}

@MainActor @Test
func fastFollowupsCheckInboxesAndPendingFoldersBeforeRepeatingMaintenance() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let mail = SyncMailboxes()
  let client = syncTestClient(directory: directory, mail: mail)
  try await client.perform(.start)
  let account = try await linkedFixture("small", client: client)

  await client.backgroundSync()
  #expect(await mail.takeVisits("small") == ["INBOX", "A", "B"])
  await client.backgroundSync()
  #expect(await mail.takeVisits("small") == ["INBOX", "C", "D"])
  await client.backgroundSync()
  #expect(await mail.takeVisits("small") == ["INBOX"])
  #expect(await mail.providerChecks["small"] == 1)

  client.scheduleSentRefresh(account: account.id)
  await client.backgroundSync()
  #expect(await mail.takeVisits("small") == ["INBOX", "A"])
  client.lastSecondaryFolderCheck[account.id + "/D"] = .now - .seconds(91)
  await client.backgroundSync()
  #expect(await mail.takeVisits("small") == ["INBOX", "D"])

  try await client.perform(.synchronize)
  #expect(await mail.takeVisits("small") == ["INBOX", "A", "B"])
  #expect(await mail.providerChecks["small"] == 2)
}

@MainActor @Test
func onlyVisibleSyncIssueChangesPublish() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  var publications = 0
  let observation = client.objectWillChange.sink { publications += 1 }
  defer { observation.cancel() }
  client.setSyncIssue(nil, account: "test", operation: "inbox")
  client.setSyncIssue("Inbox error", account: "test", operation: "inbox")
  client.setSyncIssue("Inbox error", account: "test", operation: "inbox")
  client.setSyncIssue("Other error", account: "test", operation: "secondary")
  #expect(publications == 1 && client.state.accountSync["test"]?.issue == "Inbox error")
  client.setSyncIssue(nil, account: "test", operation: "inbox")
  #expect(publications == 2 && client.state.accountSync["test"]?.issue == "Other error")
  client.setSyncIssue(nil, account: "test", operation: "secondary")
  #expect(publications == 3 && client.state.accountSync["test"]?.issue == nil)
  client.setSyncIssue("Private server response", account: "user@example.test", operation: "headers/Private folder",
                      cause: StoreError("Private server response"))
  let entries = try await client.recentDiagnostics()
  #expect(entries.first?.detail.contains("headers") == true)
  #expect(entries.allSatisfy { !$0.detail.contains("Private") && !$0.detail.contains("@") })
}

@Test
func folderSyncPagesPreserveUIDOrderingAcrossDuplicatesAndNamespaceChanges() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let store = try MessageStore(file: directory.appending(path: "Mail.sqlite"))
  let account = UUID()
  let known = (1...80).map { UInt32($0 * 2) }
  for uid in known {
    let row = IndexedMessage(location: MailLocation(account, "INBOX", 7, uid), timestamp: Int64(uid),
      sender: "test@example.org", subject: "Synthetic", snippet: "", read: false, flagged: false,
      historical: true, complete: false, header: Data())
    try await store.upsert(row, body: nil, text: "")
  }
  // UID 2 vanished, the remaining even UIDs were cached, and the incoming list is unordered.
  let missing = (1...80).map { UInt32($0 * 2 - 1) }
  let uids = Array(known.dropFirst()) + missing + [139, 151, 160]
  let inventory = FolderInventory(uidValidity: 7, uids: uids)
  let previous = ScopeMarker(validity: 7, highUID: 140)
  let regular = try await MailClient.planFolderSync(inventory, account: account, folder: "INBOX", repository: store,
    previous: previous, flagOffset: 32, linked: true, arrivalsOnly: false)
  #expect(regular.baseline == 140 && regular.pending == 80)
  #expect(regular.headers == Array(missing.reversed().prefix(64)))
  #expect(regular.flags == Array(known.reversed().dropFirst(32).prefix(32)) && regular.nextOffset == 64)
  #expect(try await store.byLocation(MailLocation(account, "INBOX", 7, 2)) == nil)

  let worker = try await MailClient.planFolderSync(inventory, account: account, folder: "INBOX", repository: store,
    previous: previous, flagOffset: 0, linked: true, arrivalsOnly: true)
  #expect(worker.headers == missing.reversed().filter { $0 > 140 })
  #expect(worker.pending == worker.headers.count && worker.flags.isEmpty)
  let rollover = try await MailClient.planFolderSync(FolderInventory(uidValidity: 8, uids: [4, 2]),
    account: account, folder: "INBOX", repository: store, previous: previous, flagOffset: 64,
    linked: true, arrivalsOnly: true)
  #expect(rollover.baseline == 4 && rollover.pending == 0 && rollover.headers.isEmpty)
  #expect(try await store.byLocation(MailLocation(account, "INBOX", 7, 160)) == nil)
}

@MainActor @Test
func backgroundAlertWorkerChecksOnlyNewInboxMailAndRetriesAfterHandoff() async throws {
  @MainActor final class Access {
    var appleMail = false
    var broker = false
  }
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let mail = SyncMailboxes()
  await mail.resumeLargeInbox()
  let front = syncTestClient(directory: directory, mail: mail)
  try await front.perform(.start)
  let account = try await linkedFixture("large", client: front)
  var delivered: [MailAlertEvent] = []
  front.configureAlerts(mode: { .all }) { delivered.append($0) }
  try await front.perform(.synchronize)
  #expect(delivered.isEmpty)
  _ = await mail.takeVisits("large")

  let worker = syncTestClient(directory: directory, mail: mail)
  let access = Access()
  worker.configureAlerts(mode: { .all }) { event in
    if !access.broker { throw StoreError("Test delivery unavailable") }
    delivered.append(event)
  }
  try await worker.startAlertWorker(mayCheckAppleMail: { access.appleMail })
  await mail.addArrival()
  await worker.pollAlertInboxes()
  #expect(await mail.takeVisits("large").isEmpty)
  access.appleMail = true
  await worker.pollAlertInboxes()
  #expect(await mail.takeVisits("large") == ["INBOX"])
  #expect(delivered.isEmpty)
  let pending = try await worker.repository.pendingArrivalAlerts()
  #expect(pending.count == 1)
  let id = try #require(pending.first)
  #expect(try await worker.eligibleMailAlert(id: id, accountID: UUID().uuidString) == nil)
  access.broker = true
  await worker.pollAlertInboxes()
  #expect(delivered.map(\.id) == [id])
  #expect(delivered.first?.accountID == account.id)
  #expect(try await worker.repository.pendingArrivalAlerts().isEmpty)
  let restarted = syncTestClient(directory: directory, mail: mail)
  restarted.configureAlerts(mode: { .all }) { delivered.append($0) }
  try await restarted.perform(.start)
  try await restarted.perform(.synchronize)
  #expect(delivered.count == 1)
  let log = try await restarted.recentDiagnostics()
  #expect(log.contains { $0.source == "Mail worker" && $0.event == "Notification delivered" })
  #expect(log.contains { $0.source == "Daymail" && $0.event == "Sync pass" })
  #expect(log.allSatisfy { !$0.detail.contains("Test delivery unavailable") })
}

@MainActor @Test
func emptyLibraryStopsPollingAndClearsTheLastAccountsStatus() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = syncTestClient(directory: directory, mail: SyncMailboxes())
  try await client.perform(.start)
  let account = try await linkedFixture("small", client: client)
  client.environment.schedulesBackgroundWork = true
  client.scheduleNextSync(after: .seconds(90))
  let scheduled = try #require(client.timer)
  client.state.syncFailure = "Sync failed"
  client.state.status = "Sync failed"
  try await client.perform(.removeAccount(account.id))
  #expect(scheduled.isCancelled && client.timer == nil)
  #expect(client.state.syncFailure == nil && client.state.status.isEmpty)
  client.scheduleNextSync(after: .zero)
  #expect(client.timer == nil)
  let previousListGeneration = client.listGeneration
  await client.backgroundSync()
  #expect(client.listGeneration == previousListGeneration)
}

@MainActor @Test
func failedPassRemainsVisibleUntilTheNextSuccessfulCheck() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = syncTestClient(directory: directory, mail: SyncMailboxes())
  try await client.perform(.start)
  _ = try await linkedFixture("small", client: client)

  // Temporarily make the list query fail in this synthetic library.
  var db: OpaquePointer?
  try #require(sqlite3_open_v2(directory.appending(path: "Mail.sqlite").path, &db,
                               SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
  defer { sqlite3_close(db) }
  try #require(sqlite3_exec(db, "ALTER TABLE messages RENAME TO unavailable", nil, nil, nil) == SQLITE_OK)
  await client.backgroundSync()
  #expect(client.state.syncFailure != nil && !client.state.busy && client.state.syncProgress == nil)
  try #require(sqlite3_exec(db, "ALTER TABLE unavailable RENAME TO messages", nil, nil, nil) == SQLITE_OK)
  try await client.perform(.synchronize)
  #expect(client.state.syncFailure == nil && client.syncIssues.isEmpty)
}

@MainActor @Test
func dotInventoryUsesExistingSyncWithoutNativeAlertDependency() async throws {
  for native in [false, true] {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let mail = SyncMailboxes()
    await mail.resumeLargeInbox()
    let client = syncTestClient(directory: directory, mail: mail)
    try await client.perform(.start)
    let account = try await linkedFixture("large", client: client)
    let other = try await linkedFixture("small", client: client)
    try await client.perform(.synchronize)
    await mail.addArrival()
    let access = try await client.grantDotFeed(accountID: account.id, exclusive: false)
    let grant = try #require(client.dotGrants[account.id])
    #expect(client.dotGrants[other.id] == nil)
    let cursor = try await client.repository.dotChanges(grant: grant, revision: account.analysisRevision,
                                                         cursor: nil, limit: 25).nextCursor
    try await client.perform(.synchronize)
    let quiet = try await client.repository.dotChanges(grant: grant, revision: account.analysisRevision,
                                                       cursor: cursor, limit: 25)
    #expect(quiet.changes.isEmpty)
    var nativeCount = 0
    if native { client.configureAlerts(mode: { .all }) { _ in nativeCount += 1 } }
    await mail.addArrival()
    try await client.perform(.synchronize)
    let page = try await client.repository.dotChanges(grant: grant, revision: account.analysisRevision,
                                                       cursor: cursor, limit: 25)
    #expect(page.changes.count == 1 && page.changes.first?.state == "pending")
    #expect(nativeCount == (native ? 1 : 0))
    let work = try await client.repository.pendingArrivalAlerts()
    #expect(work.isEmpty)
    let request = try JSONSerialization.data(withJSONObject: ["key":access.components(separatedBy: ".")[2],
      "tool":"daymail_list_changes", "arguments":["cursor": cursor]])
    let fresh = try JSONSerialization.jsonObject(with: await client.dotRequest(request)) as? [String: Any]
    #expect(fresh?["coverage"] as? String == "current" && fresh?["alert_owner"] as? Bool == false)
    await mail.failProvider(true)
    try await client.perform(.synchronize)
    let partial = try JSONSerialization.jsonObject(with: await client.dotRequest(request)) as? [String: Any]
    #expect(partial?["coverage"] as? String == "partial")
    try await client.revokeDotAccess(accountID: account.id)
    #expect(client.dotListener == nil)
  }
}

@MainActor @Test
func dotReadOnlyGrantDuringSyncWaitsForANewInventory() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let mail = SyncMailboxes()
  let client = syncTestClient(directory: directory, mail: mail)
  try await client.perform(.start)
  let account = try await linkedFixture("large", client: client)
  client.configureAlerts(mode: { .important }, deliver: { _ in Issue.record("Unexpected native alert") })
  let pass = Task { await client.backgroundSync() }
  let timeout = ContinuousClock.now + .seconds(4)
  while await !mail.waitingOnInbox && ContinuousClock.now < timeout {
    try await Task.sleep(for: .milliseconds(5))
  }
  let inProgress = await mail.waitingOnInbox && client.syncing
  let access: String
  do {
    access = try await client.grantDotFeed(accountID: account.id, exclusive: false)
  } catch {
    await mail.resumeLargeInbox()
    await pass.value
    throw error
  }
  #expect(inProgress && access.hasPrefix("feed."))
  await mail.resumeLargeInbox()
  await pass.value
  let grant = try #require(client.dotGrants[account.id])
  #expect(!grant.exclusive && client.alertMode() == .important)
  #expect(client.dotChecks[account.id]?["inbox"] == nil)
  func page(_ cursor: String?) async throws -> DotPage {
    try await client.repository.dotChanges(grant: grant, revision: account.analysisRevision, cursor: cursor, limit: 25)
  }
  let start = try await page(nil).nextCursor
  await mail.addArrival()
  try await client.perform(.synchronize)
  #expect(try await page(start).changes.isEmpty)
  await mail.addArrival()
  try await client.perform(.synchronize)
  #expect(try await page(start).changes.count == 1)
  try await client.revokeDotAccess(accountID: account.id)
}
