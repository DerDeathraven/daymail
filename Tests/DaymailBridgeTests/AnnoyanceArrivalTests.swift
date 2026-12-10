#if DEBUG
import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"] != nil))
func localArrivalTriageSeparatesMessagesFromOneListedSender() async throws {
  let cache = try #require(ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"])
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let runtime = directory.appending(path: "Intelligence")
  try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
  try FileManager.default.createSymbolicLink(at: runtime.appending(path: "Models"),
    withDestinationURL: URL(fileURLWithPath: cache).appending(path: "Models"))
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  try await client.perform(.start)
  try #require(client.state.modelInstalled)
  var settings = fixtureAccount("studio-reader")
  settings.trustedAuthService = "inbound.example"
  client.accounts[settings.id] = AccountMailbox(settings: settings, folders: ["INBOX"])
  let account = try #require(UUID(uuidString: settings.id))
  let sender = "Studio Workshop <hello@workshop.example>"
  try await client.perform(.addAnnoyanceRule(.sender, "hello@workshop.example"))

  func arrive(_ uid: UInt32, _ subject: String, _ body: String, authenticated: Bool = true) async throws -> String {
    let auth = authenticated ? "Authentication-Results: inbound.example; dkim=pass; dmarc=pass\r\n" : ""
    let raw = Data(("From: " + sender + "\r\n" + auth + "Subject: " + subject + "\r\n\r\n" + body).utf8)
    let remote = RemoteMessage(uid: uid, subject: subject, sender: sender, date: Date(), text: body, raw: raw)
    return try await client.cache(remote, in: MailLocation(account, "INBOX", 1, uid),
                                  body: true, historical: false)
  }
  let newsletter = try await arrive(1, "Weekly studio newsletter",
    "This week's newsletter features our new paper colours and a round-up of designs from the studio. Browse our spring collection whenever you like.")
  let deadline = try await arrive(2, "Decision needed today on your booked print run",
    "The paper specified for your confirmed print job is unavailable. Please reply by noon today to approve the substitute stock or reschedule the print run. Without your decision we must stop the job.", authenticated: false)
  let action = try await arrive(3, "Paper finish for your print order 4281",
    "Hello Casey, the two proofs for your order are ready. At our appointment yesterday you asked for a reminder to choose the finish. Would you like the matte or satin finish? Please reply with your choice so I can finish your order. Thank you, Lea at Studio Workshop.")

  try await client.perform(.list(.inbox, query: "", more: false))
  #expect(client.state.messages.isEmpty)
  await client.processAnalysis()
  let actionRow = try await client.required(action)
  let decision = client.assessment(actionRow).result
  #expect(actionRow.annoyanceDisposition == .important,
    "Synthetic decision: \(String(describing: decision)); pending: \(actionRow.analysisPending); queue: \(client.state.archiveAnalysisStatus)")
  // The model can interpret the urgent, unverified request differently across revisions.
  // A warning must never use the importance exception.
  let deadlineRow = try await client.required(deadline)
  if deadlineRow.riskBand != .safe { #expect(deadlineRow.isAnnoyanceHeld) }
  let held = deadlineRow.isAnnoyanceHeld ? [deadline, newsletter] : [newsletter]
  let admitted = deadlineRow.isAnnoyanceHeld ? [action] : [action, deadline]
  try await client.perform(.list(.annoyance, query: "", more: false))
  #expect(Set(client.state.messages.map(\.id)) == Set(held))
  try await client.perform(.list(.inbox, query: "", more: false))
  #expect(Set(client.state.messages.map(\.id)) == Set(admitted))
  try await client.perform(.list(.smartTag(.important), query: "", more: false))
  #expect(Set(client.state.messages.map(\.id)) == Set(admitted))
  #expect(client.state.cloudPayloads.isEmpty)
}
#endif
