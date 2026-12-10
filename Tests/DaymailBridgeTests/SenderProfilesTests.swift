import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge

@MainActor @Test
func profileSourcePreviewStaysInItsAccountAndPreservesTheDraft() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  try await client.perform(.start)
  var account = AccountSettings()
  account.address = "owner@personal.example"
  account.trustedAuthService = "mx.receiver.example"
  try await client.storeAccount(account)
  var other = AccountSettings()
  other.address = "owner@work.example"
  try await client.storeAccount(other)
  let raw = "From: Maya <maya@studio.example>\r\n" +
    "Authentication-Results: mx.receiver.example; dmarc=pass header.from=studio.example\r\n\r\n"
  let mail = RemoteMessage(uid: 4, subject: "Engineering", sender: "Maya <maya@studio.example>",
      date: .now, text: "The team can meet on Thursday.", raw: Data(raw.utf8))
  let location = MailLocation(try #require(UUID(uuidString: account.id)), "INBOX", 1, 4)
  let id = try await client.cache(mail, in: location, body: true, historical: true)
  var draft = ComposeDraft()
  draft.accountID = account.id
  draft.body = "My unfinished email"
  client.state.editingDraft = draft

  let preview = try await client.profileSource(accountID: account.id, id: id)
  #expect(preview.id == id && preview.body == mail.text)
  try await client.maintainProfiles(limit: 10)
  let profile = try #require(try await client.senderProfile(accountID: account.id,
      address: "maya@studio.example", selectedMessageID: id))
  #expect(client.authenticatedDomain(for: profile) == "studio.example")
  #expect(try await !client.required(id).read)
  #expect(client.state.selected == nil && client.state.editingDraft == draft)
  await #expect(throws: StoreError.self) {
    try await client.profileSource(accountID: other.id, id: id)
  }
  account.trustedAuthService = nil
  try await client.storeAccount(account)
  #expect(client.authenticatedDomain(for: profile) == nil)
  #expect(client.transports.isEmpty)
}

@Test func profileRecipientSelectionUsesCompleteAddressesAndExcludesTheOwner() {
  let fields = ["\"Recruiter, Maya\" <MAYA@studio.example>, owner@example.net",
                "sam@studio.example; maya@studio.example", "incomplete"]
  #expect(MailClient.profileAddresses(fields, excluding: "owner@example.net") ==
          ["maya@studio.example", "sam@studio.example"])
}
