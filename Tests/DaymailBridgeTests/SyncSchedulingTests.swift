import Foundation
import MailStore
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
                        ["name": "A"], ["name": "B"], ["name": "C"], ["name": "D"]])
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
}
