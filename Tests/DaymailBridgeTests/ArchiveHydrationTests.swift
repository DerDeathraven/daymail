#if DEBUG
import Foundation
import MailStore
import Testing
@testable import DaymailBridge
@testable import MailTransportKit

/// This endpoint accepts only read operations. It can replace the envelope in the same Apple Mail slot.
private actor ArchiveMailbox {
  let header = RemoteMessage(uid: 42, subject: "Parcel redelivery",
    sender: "Hermes Paketversand <dispatch@unrelated.example.jp>", date: Date(timeIntervalSince1970: 1_700_000_000),
    messageID: "<parcel@example.org>")
  private(set) var operations: [String] = []
  private(set) var capacity: ArchiveCapacity = .paused("CPU busy")
  private var originalInSlot = false

  func setAvailable(original: Bool) {
    capacity = .available
    originalInSlot = original
  }

  func execute(_ request: AppleMailRequest) throws -> Data {
    operations.append(request.op)
    #expect(request.accountID == "archive-test" && request.folder == "Archive")
    let value: Any
    switch request.op {
    case "inventory":
      value = [header.uid]
    case "fetch":
      #expect(request.uids == [header.uid] && request.body == true)
      let id = originalInSlot ? "parcel@example.org" : "another@example.org"
      let source = ["From: " + header.sender, "Subject: " + header.subject, "Message-ID: <" + id + ">",
                    "Content-Type: text/plain; charset=UTF-8", "", "Please arrange redelivery at https://is.gd/example."].joined(separator: "\r\n")
      value = [["uid": header.uid, "subject": header.subject, "sender": header.sender, "timestamp": header.date.timeIntervalSince1970,
                "read": false, "flagged": false, "messageID": id, "source": source] as [String: Any]]
      // Simulate CPU becoming busy during a successful remote body fetch.
      if originalInSlot { capacity = .paused("CPU busy") }
    default:
      Issue.record("Unexpected Apple Mail operation: \(request.op)")
      throw AppleMailAutomationError.unsupported
    }
    return try JSONSerialization.data(withJSONObject: ["ok": true, "value": value])
  }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"] != nil))
func oldArchiveHeaderFetchChecksIdentityAndCapacityBeforeAnalysis() async throws {
  let modelCache = try #require(ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"])
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let runtime = directory.appending(path: "Intelligence")
  try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
  try FileManager.default.createSymbolicLink(at: runtime.appending(path: "Models"),
    withDestinationURL: URL(fileURLWithPath: modelCache).appending(path: "Models"))

  let mailbox = ArchiveMailbox()
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  client.environment.archiveCapacity = { await mailbox.capacity }
  client.environment.makeAppleMailTransport = { id, address in
    AppleMailTransport(accountID: id, address: address) { request in try await mailbox.execute(request) }
  }
  try await client.perform(.start)
  try #require(client.state.modelInstalled && !client.state.analysisPromptVersion.isEmpty)
  var account = AccountSettings()
  account.name = "Archive fixture"
  account.address = "reader@example.org"
  account.appleMailAccountID = "archive-test"
  account.mode = .local
  try await client.storeAccount(account)
  let header = mailbox.header
  let inventory = try await client.transport(account.id).inventory(folder: "Archive")
  let uuid = try #require(UUID(uuidString: account.id))
  let location = MailLocation(uuid, "Archive", inventory.uidValidity, header.uid)
  let id = try await client.cache(header, in: location, body: false, historical: true)
  await client.processAnalysis(archiveLimit: 1)
  #expect(await mailbox.operations == ["inventory"])
  #expect(try await client.repository.body(id) == nil)

  // A reused numeric slot must never attach another message's body.
  await mailbox.setAvailable(original: false)
  await client.processAnalysis(archiveLimit: 1)
  #expect(await mailbox.operations == ["inventory", "fetch"])
  #expect(try await client.repository.body(id) == nil)
  #expect(try await client.required(id).analysisRevision == nil)
  try await client.repository.deferArchive(id, until: .distantPast)

  await mailbox.setAvailable(original: true)
  await client.processAnalysis(archiveLimit: 1)
  let bytes = try #require(try await client.repository.body(id))
  let cached = try PropertyListDecoder().decode(RemoteMessage.self, from: bytes)
  #expect(cached.messageID == header.messageID && cached.text.contains("arrange redelivery"))
  #expect(try await client.required(id).analysisRevision == nil)
  #expect(await mailbox.operations == ["inventory", "fetch", "fetch"])

  await mailbox.setAvailable(original: true)
  await client.processAnalysis(archiveLimit: 1)
  let analyzed = try await client.required(id)
  #expect(analyzed.analysisRevision == client.state.analysisPromptVersion && analyzed.riskBand == .scam)
  #expect(analyzed.location == location && !analyzed.read && !analyzed.flagged)
  #expect(await mailbox.operations == ["inventory", "fetch", "fetch"])
  #expect(client.events.isEmpty && client.state.cloudPayloads.isEmpty)
}
#endif
