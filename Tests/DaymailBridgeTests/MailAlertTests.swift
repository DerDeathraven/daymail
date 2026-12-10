import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge
@testable import MailIntelligence

@MainActor private final class AlertPreferences {
  var mode: MailAlertMode? = .important
}

private actor AlertTestModel: LocalInference {
  private var answers = [
    "Invalid model response",
    #"{"risk":"ordinary","importance":"high","actionNeeded":true,"category":"Action","explanation":"The clinic asks for confirmation.","uncertain":false}"#,
    #"{"risk":"ordinary","importance":"low","actionNeeded":false,"category":"Other","explanation":"The publisher sent a routine update.","uncertain":false}"#
  ]
  func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
    try #require(!answers.isEmpty)
    return answers.removeFirst()
  }
}

@MainActor @Test
func arrivalAlertsRespectTriageHoldsAccountScopeAndStableIdentity() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  try await client.perform(.start)
  let settings = AccountSettings()
  let account = try #require(UUID(uuidString: settings.id))
  client.accounts[settings.id] = AccountMailbox(settings: settings, folders: ["INBOX"])
  let preferences = AlertPreferences()
  var events: [MailAlertEvent] = []
  client.configureAlerts(mode: { preferences.mode }) { events.append($0) }
  func insert(_ uid: UInt32, historical: Bool = false) async throws -> String {
    let remote = RemoteMessage(uid: uid, subject: "Synthetic alert", sender: "Sender <test@example.org>",
                               date: Date(), text: "Synthetic content.")
    return try await client.cache(remote, in: MailLocation(account, "INBOX", 1, uid),
                                  body: true, historical: historical, enqueueAlert: true)
  }
  let ordinary = try await insert(1), important = try await insert(2)
  let historical = try await insert(3, historical: true)
  #expect(try await client.repository.arrivalAlertVerdict(historical) == nil)
  try await client.retryPendingAlerts()
  #expect(events.isEmpty)
  let importantAssessment = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"high","actionNeeded":true,"category":"Action","explanation":"Please confirm","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
  func finish(_ id: String, important: Bool, archive: Bool = false) async throws {
    let row = try await client.required(id)
    let didFinish = try await client.repository.finishAnalysis(row, result: importantAssessment, attention: important,
      review: false, riskBand: .safe, smartTags: [], revision: "synthetic", archive: archive,
      arrivalImportant: archive ? nil : important)
    #expect(didFinish)
  }
  try await finish(ordinary, important: false)
  try await finish(important, important: true)
  #expect(try await client.eligibleMailAlert(id: important, accountID: UUID().uuidString) == nil)
  try await client.retryPendingAlerts()
  #expect(events.map(\.id) == [important])

  preferences.mode = .all
  #expect(try await insert(2) == important)
  let archived = try await insert(4)
  try await finish(archived, important: true, archive: true)
  try await client.retryPendingAlerts()
  #expect(events.count == 1)
  let rule = try AnnoyanceRule(kind: .sender, value: "test@example.org")
  try await client.repository.addAnnoyanceRule(rule)
  let held = try await insert(5)
  try await client.retryPendingAlerts()
  let heldRow = try await client.required(held)
  #expect(events.count == 1 && heldRow.isAnnoyanceHeld)
  try await finish(held, important: true)
  try await client.retryPendingAlerts()
  #expect(events.map(\.id) == [important, held])

  let removed = try await insert(6)
  try await client.repository.forgetMessage(removed, at: MailLocation(account, "INBOX", 1, 6))
  #expect(try await client.repository.arrivalAlertVerdict(removed) == nil)
  _ = try await insert(7)
  preferences.mode = nil
  try await client.discardPendingMailAlerts()
  preferences.mode = .all
  #expect(try await client.repository.pendingArrivalAlerts().isEmpty)
}

@MainActor @Test
func alertWorkerRetriesAnInconclusiveArrivalAndPreservesOrdinaryForegroundWork() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  var alerts: [MailAlertEvent] = []
  client.configureAlerts(mode: { .important }) { alerts.append($0) }
  try await client.startAlertWorker()
  let account = AccountSettings()
  let uuid = try #require(UUID(uuidString: account.id))
  client.accounts[account.id] = AccountMailbox(settings: account, folders: ["INBOX"])
  client.intelligence = try IntelligenceEngine(directory: directory, embedded: EmbeddedModel(directory: directory),
                                               local: AlertTestModel(), cloud: OpenAIAnalysis())
  let rule = try AnnoyanceRule(kind: .sender, value: "clinic@example.org")
  try await client.repository.addAnnoyanceRule(rule)
  let appointment = RemoteMessage(uid: 4, subject: "Please confirm your appointment",
    sender: "Clinic <clinic@example.org>", date: Date(), text: "Please confirm your appointment with our clinic tomorrow. Reply to this message to confirm you can attend.")
  let id = try await client.cache(appointment, in: MailLocation(uuid, "INBOX", 1, 4), body: true,
                                  historical: false, enqueueAlert: true)
  let first = try await client.required(id)
  #expect(first.isAnnoyanceHeld)
  try await client.assessWorkerAlert(first)
  #expect(alerts.isEmpty)
  #expect(try await client.repository.nextArrivalAlertAssessments(limit: 5).isEmpty)
  #expect(try await client.repository.arrivalAlertVerdict(id) == .awaitingAssessment)
  try await client.repository.deferArchive(id, until: .distantPast)
  let next = try #require(try await client.repository.nextArrivalAlertAssessments(limit: 5).first)
  try await client.assessWorkerAlert(next)
  #expect(alerts.map(\.id) == [id])
  let released = try await client.required(id)
  #expect(!released.isAnnoyanceHeld && released.riskBand == .safe)

  let bulletin = RemoteMessage(uid: 5, subject: "Office hours", sender: "office@example.org",
    date: Date(), text: "The office will keep its regular opening hours this week. This is the weekly update for everyone.")
  let ordinary = try await client.cache(bulletin, in: MailLocation(uuid, "INBOX", 1, 5), body: true,
                                        historical: false, enqueueAlert: true)
  try await client.assessWorkerAlert(try await client.required(ordinary))
  #expect(try await client.repository.arrivalAlertVerdict(ordinary) == nil)
  #expect(try await client.repository.nextAnalysis(historical: false)?.id == ordinary)
  #expect(alerts.count == 1)
}
