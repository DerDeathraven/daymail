import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge
@testable import MailIntelligence

private struct ProfileInference: LocalInference {
  func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
    let fields = try JSONDecoder().decode([String: String].self, from: Data(input.utf8))
    let subject = try #require(fields["subject"])
    let role = fields["author"] == "owner" ? "You" : "Maya"
    return String(decoding: try JSONEncoder().encode(["text": role + " wrote about " + subject,
                                                       "evidenceQuote": subject]), as: UTF8.self)
  }
}

@MainActor @Test
func profileWorkerPublishesDailyCountsAndCrossThreadSources() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment.schedulesBackgroundWork = false
  client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
  try await client.perform(.start)
  client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "TestAI"),
    embedded: EmbeddedModel(directory: directory), local: ProfileInference(), cloud: OpenAIAnalysis())
  var settings = AccountSettings()
  settings.address = "owner@example.test"
  settings.trustedAuthService = "mx.receiver.test"
  try await client.storeAccount(settings)
  let account = try #require(UUID(uuidString: settings.id))
  let maya = "maya@studio.test"
  let newsletter = "digest@studio.test"
  let start = Date(timeIntervalSince1970: 1_700_000_000)
  let later = start.addingTimeInterval(60)
  func add(_ n: UInt32, from: String, to: [String], subject: String, body: String,
           folder: String = "INBOX", wire: String? = nil, raw: String? = nil) async throws -> String {
    let date = start.addingTimeInterval(TimeInterval(n))
    let source = RemoteMessage(uid: n, subject: subject, sender: from, to: to, date: date,
      messageID: wire ?? "<turn-\(n)@studio.test>", text: body, raw: raw.map { Data($0.utf8) })
    return try await client.cache(source, in: MailLocation(account, folder, 1, n), body: true, historical: true)
  }

  let first = try await add(1, from: "Maya Recruiter <\(maya)>", to: [settings.address],
    subject: "Engineering role", body: "Are you interested?\n\n-- \nMaya Recruiter\nRecruiter at Studio")
  let sent = try await add(2, from: "my.alias@example.test", to: [maya], subject: "My availability",
    body: "I can talk Thursday.", folder: "Sent")
  _ = try await add(3, from: maya, to: [settings.address], subject: "Engineering role",
                    body: "Are you interested?", folder: "Archive", wire: "<turn-1@studio.test>")
  let third = try await add(4, from: "Maya Recruiter <\(maya)>", to: [settings.address],
    subject: "A new opportunity", body: "Another team has an opening.")
  let listHeader = "From: \(newsletter)\r\nList-ID: Weekly studio news <weekly.studio.test>\r\n" +
    "Authentication-Results: mx.receiver.test; dmarc=pass header.from=studio.test\r\n\r\n"
  let issue = try await add(5, from: "Studio publication <\(newsletter)>", to: [settings.address],
    subject: "Weekly digest", body: "This week's highlights.", raw: listHeader)
  let duplicate = try await add(6, from: "Studio publication <\(newsletter)>", to: [settings.address],
    subject: "Weekly digest", body: "This week's highlights.", folder: "All Mail", wire: "<turn-5@studio.test>", raw: listHeader)
  _ = try await add(7, from: settings.address, to: [maya], subject: "Never sent", body: "Draft only", folder: "Drafts")
  for (offset, address) in ["orchard.edition@gmail.com", "rail.edition@gmail.com"].enumerated() {
    _ = try await add(UInt32(10 + offset), from: address, to: [settings.address], subject: "Weekly digest",
      body: "Independent publication.", raw: "From: \(address)\r\nList-ID: Weekly digest <issue.publisher.test>\r\n\r\n")
  }
  try await client.maintainProfiles(limit: 48, now: start)
  #expect(!client.state.modelInstalled)
  let person = try #require(try await client.senderProfile(accountID: settings.id, address: maya, selectedMessageID: first))
  #expect(person.kind == .person && person.detail == "Recruiter at Studio" && person.history.isEmpty)
  let publication = try #require(try await client.senderProfile(accountID: settings.id, address: newsletter, selectedMessageID: issue))
  #expect(publication.kind == .newsletter && publication.statistics?.received == 1)
  let duplicateProfile = try #require(try await client.senderProfile(accountID: settings.id,
    address: newsletter, selectedMessageID: duplicate))
  #expect(client.authenticatedDomain(for: duplicateProfile) == "studio.test")
  _ = try await add(8, from: "Studio publication <weekly@studio.test>", to: [settings.address],
    subject: "Weekly digest", body: "Another edition.",
    raw: "From: weekly@studio.test\r\nList-ID: Weekly studio news <weekly.studio.test>\r\n\r\n")
  try await client.maintainProfiles(limit: 48, now: later)
  let cached = try #require(try await client.senderProfile(accountID: settings.id, address: newsletter))
  #expect(cached.statistics?.received == 1)
  try await client.maintainProfiles(limit: 48, now: start.addingTimeInterval(86_400))
  let nextDay = try #require(try await client.senderProfile(accountID: settings.id, address: newsletter))
  #expect(nextDay.statistics?.received == 2)
  let independent = try #require(try await client.senderProfile(accountID: settings.id, address: "orchard.edition@gmail.com"))
  #expect(independent.statistics?.received == 1)

  for _ in 0..<4 {
    guard let work = try await client.repository.nextProfileSummary(now: .now, cachedOnly: true) else { break }
    try await client.processProfileSummary(work)
  }
  let history = try #require(try await client.senderProfile(accountID: settings.id, address: maya, selectedMessageID: third))
  #expect(history.history.map(\.summary) == ["You wrote about My availability", "Maya wrote about Engineering role"])
  #expect(history.history.first?.sourceID == sent)
  let compose = try #require(try await client.senderProfile(accountID: settings.id, address: maya))
  #expect(compose.history.count == 3)
  #expect(try await client.repository.nextProfileSummary(now: .now, cachedOnly: true) == nil)
  #expect(client.transports.isEmpty && client.state.cloudPayloads.isEmpty)
}

@Test func profileTypeDistinguishesServiceNoticesFromDirectCorrespondenceAtOneCompany() {
  let account = UUID(), owner = "owner@example.test", support = "support@studio.test"
  var settings = AccountSettings()
  settings.address = owner
  func classify(_ subject: String, _ from: String, submitted: String? = nil, list: String? = nil,
                receipt: Bool = false, references: [String] = []) -> ProfileKind? {
    var row = IndexedMessage(location: MailLocation(account, "INBOX", 1, 1), timestamp: 0,
      sender: from, subject: subject, snippet: "", read: false, flagged: false, historical: true,
      complete: true, header: Data())
    if receipt {
      row.riskBand = .safe
      row.analysis = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Receipts","explanation":"Order receipt","reviewReasons":[],"source":"local"}}"#.utf8)
    }
    let raw = (["From: " + from] + (submitted.map { ["Auto-Submitted: " + $0] } ?? []) +
               (list.map { ["List-ID: " + $0] } ?? [])).joined(separator: "\r\n") + "\r\n\r\n"
    let message = RemoteMessage(uid: 1, subject: subject, sender: from, to: [owner], date: .now,
      references: references, text: "Synthetic body", raw: Data(raw.utf8))
    return MailClient.profileParticipants(row: row, remote: message, settings: settings).first?.kind
  }
  #expect(classify("Receipt", support, receipt: true) == .company)
  #expect(classify("A follow-up", support, receipt: true, references: ["<order@studio.test>"]) == .person)
  #expect(classify("Re: An invoice question", "Maya <billing@studio.test>") == .person)
  #expect(classify("Issue 5", "hello@studio.test", list: "Studio weekly digest <news.studio.test>") == .newsletter)
  #expect(classify("Appointment confirmed", "hello@studio.test", submitted: "auto-generated") == .company)
  #expect(classify("Back on Monday", "maya@studio.test", submitted: "auto-replied") == .person)
  #expect(classify("A new opportunity", "maya@studio.test") == .person)
  var outgoing = IndexedMessage(location: MailLocation(account, "Sent", 1, 2), timestamp: 1,
    sender: owner, subject: "Two recipients", snippet: "", read: false, flagged: false,
    historical: false, complete: true, header: Data())
  outgoing.isConversationSent = true
  let message = RemoteMessage(uid: 2, subject: outgoing.subject, sender: owner,
    to: ["billing@studio.test", "maya@studio.test"], date: .now)
  let recipients = MailClient.profileParticipants(row: outgoing, remote: message, settings: settings)
  #expect(recipients.map(\.kind) == [.company, .person])
  #expect(recipients.map(\.organizationKey) == ["studio.test", nil])
}
