import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge

@MainActor @Test
func notificationPreviewKeepsMailboxSelectionAndOpensTheExactReply() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  try await client.perform(.start)
  let account = AccountSettings()
  client.accounts[account.id] = AccountMailbox(settings: account, folders: ["INBOX"])
  let uuid = try #require(UUID(uuidString: account.id))
  func seed(_ uid: UInt32, parent: String? = nil) async throws -> String {
    var mail = RemoteMessage(uid: uid, subject: "Example \(uid)", sender: "Example <sender@example.org>",
                             date: Date(timeIntervalSince1970: Double(uid)), text: "Body \(uid)")
    mail.messageID = "<message\(uid)@example.org>"
    mail.references = parent.map { [$0] } ?? []
    return try await client.cache(mail, in: MailLocation(uuid, "INBOX", 1, uid), body: true, historical: false)
  }
  let older = try await seed(1)
  let latest = try await seed(2, parent: "<message1@example.org>")
  try await client.perform(.list(.inbox, query: "", more: false))
  try await client.perform(.open(latest))
  let before = client.state.conversation
  let preview = try await client.notificationPreview(older, accountID: account.id)
  #expect(preview.id == older && preview.body == "Body 1")
  #expect(!preview.isRead && client.state.selected?.id == latest)
  #expect(client.state.conversation == before && before.count == 2)
  #expect(try await !client.required(older).read)
  let assessment = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Example","explanation":"Synthetic result","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
  try await client.repository.analyze(older, result: assessment, attention: false, review: false, riskBand: .safe)
  let updated = try #require(try await client.refreshedNotificationPreview(preview))
  #expect(updated.body == preview.body && updated.riskBand == .safe)
  #expect(try await client.refreshedNotificationPreview(updated) == nil)
  #expect(client.state.selected?.id == latest)
  await #expect(throws: StoreError.self) {
    _ = try await client.notificationPreview(older, accountID: UUID().uuidString)
  }
  try await client.perform(.list(.annoyance, query: "", more: false))
  try await client.openNotificationMessage(older)
  #expect(client.state.selected?.id == older && client.state.conversation.map(\.id) == [older, latest])
  try await client.perform(.addAnnoyanceRule(.sender, "sender@example.org"))
  await #expect(throws: StoreError.self) { _ = try await client.notificationPreview(older, accountID: nil) }
  await #expect(throws: StoreError.self) { _ = try await client.refreshedNotificationPreview(updated) }
}
