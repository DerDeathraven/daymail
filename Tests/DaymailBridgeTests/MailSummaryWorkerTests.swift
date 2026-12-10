import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge
@testable import MailIntelligence

private actor MailSummaryInference: LocalInference {
  struct Request: Decodable {
    let messages: [PreparedEvidence]
    let ownerContext: String?
  }
  private(set) var requests: [Request] = []
  private let generationGates: [AsyncStream<Void>]
  init(generationGates: [AsyncStream<Void>] = []) {
    self.generationGates = generationGates
  }
  func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
    #expect(!interactive)
    if instructions == AITask.redactionInstructions {
      return #"{"excerpts":["Please confirm the interview."],"question":""}"#
    }
    let request = try JSONDecoder().decode(Request.self, from: Data(input.utf8))
    requests.append(request)
    if requests.count <= generationGates.count {
      for await _ in generationGates[requests.count - 1] { break }
    }
    if instructions == AITask.triage.instructions {
      return #"{"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Work","explanation":"The sender shared an update.","uncertain":false}"#
    }
    let body = request.messages.map(\.body).joined(separator: " / ")
    let text = body == "Can you interview on Friday?" ? "Asks about availability for a Friday interview." : body
    return String(decoding: try JSONSerialization.data(withJSONObject: [
      "text": text, "references": request.messages.map(\.reference), "uncertain": body.contains("private-fixture"),
    ]), as: UTF8.self)
  }
}

private actor MailSummaryCodex: CodexAnalysis {
  private(set) var sends = 0
  func respond(to request: SanitizedCodexRequest, beforeDispatch: @Sendable () async throws -> Void) async throws -> String {
    try await beforeDispatch()
    #expect(!String(decoding: request.stdin, as: UTF8.self).contains("private-fixture"))
    sends += 1
    return #"{"text":"Requests confirmation for the interview.","references":[1],"uncertain":false}"#
  }
}

@MainActor @Test
func backgroundMailSummariesPublishBeforeReadingAndRefreshOnSentCopy() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment.schedulesBackgroundWork = false
  let local = MailSummaryInference()
  let codex = MailSummaryCodex()
  try await client.perform(.start)
  client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "Worker"),
    embedded: EmbeddedModel(directory: directory), local: local, cloud: OpenAIAnalysis(), codex: codex)
  var account = AccountSettings()
  account.address = "owner@example.test"
  account.mode = .codex
  account.summaryBasePrompt = "Focus on agreed dates."
  try await client.storeAccount(account)
  let uuid = try #require(UUID(uuidString: account.id))
  func add(_ message: RemoteMessage, folder: String) async throws -> String {
    try await client.cache(message, in: MailLocation(uuid, folder, 1, message.uid), body: true, historical: false)
  }
  func drain() async throws {
    for _ in 0..<12 {
      guard let job = try await client.repository.nextMailSummary(now: .now, cachedOnly: true, includeHistorical: false)
      else { return }
      try await client.processMailSummary(job)
    }
    Issue.record("Synthetic digest jobs failed to drain")
  }
  let inbound = try await add(RemoteMessage(uid: 1, subject: "Interview", sender: "maya@example.test",
    to: [account.address], date: .now, messageID: "<first@example.test>", text: "Can you interview on Friday?"), folder: "INBOX")
  let newsletter = try await add(RemoteMessage(uid: 2, subject: "Weekly", sender: "newsletter@example.test",
    date: .now, messageID: "<issue@example.test>", text: "The autumn edition covers electric ferries."), folder: "INBOX")
  try await drain()
  let first = try #require(try await client.repository.message(inbound))
  let issue = try #require(try await client.repository.message(newsletter))
  let old = try await client.repository.cachedMailSummaries(for: first)
  #expect(old.message == "Asks about availability for a Friday interview.")
  #expect(old.conversation == old.message)
  #expect(try await client.repository.cachedMailSummaries(for: issue).message == "The autumn edition covers electric ferries.")
  #expect(client.state.selected == nil)
  try await client.perform(.open(inbound))
  let opened = try #require(client.state.selected)
  #expect(opened.savedConversationSummary == old.conversation)
  await #expect(throws: CancellationError.self) { try await client.perform(.prioritizeThreadSummaries(newsletter)) }
  await #expect(throws: CancellationError.self) { try await client.perform(.prioritizeThreadSummaries(inbound)) }
  let revision = client.state.mailSummaryRevision
  _ = try await add(RemoteMessage(uid: 3, subject: "Re: Interview", sender: account.address, to: ["maya@example.test"],
    date: Date().addingTimeInterval(60), messageID: "<sent@example.test>", references: ["<first@example.test>"],
    text: "Friday morning works.\n\nOn Monday Maya wrote:\n> Can you change banks?"), folder: "Sent")
  try await drain()
  let updated = try await client.repository.cachedMailSummaries(for: first)
  #expect(updated.message == old.message)
  #expect(updated.conversation == "Can you interview on Friday? / Friday morning works.")
  #expect(client.state.selected?.id == inbound && client.state.mailSummaryRevision > revision)
  #expect(try await client.refreshedReaderSummaries(for: opened)?.conversation == updated.conversation)
  var differentScope = opened
  differentScope.conversationID = account.id + "/held/" + first.thread
  #expect(try await client.refreshedReaderSummaries(for: differentScope) == nil)
  var other = AccountSettings()
  other.address = "owner@other.example.test"
  try await client.storeAccount(other)
  differentScope = opened
  differentScope.accountID = other.id
  #expect(try await client.refreshedReaderSummaries(for: differentScope) == nil)
  let requests = await local.requests
  #expect(requests.count == 4)
  #expect(requests.allSatisfy { $0.ownerContext == account.summaryBasePrompt })
  #expect(requests.last?.messages.map(\.replyAuthor) == [.correspondent, .owner])
  #expect(client.transports.isEmpty && client.state.cloudPayloads.isEmpty)
  let visibleRevision = client.state.mailSummaryRevision
  _ = try await add(RemoteMessage(uid: 4, subject: "Another issue", sender: "newsletter@example.test",
    date: .now, messageID: "<other@example.test>", text: "The next edition covers sailing."), folder: "INBOX")
  try await drain()
  #expect(client.state.mailSummaryRevision == visibleRevision)

  let answer = try await add(RemoteMessage(uid: 5, subject: "Re: Interview", sender: "maya@example.test",
    date: Date().addingTimeInterval(120), messageID: "<inline@example.test>", references: ["<first@example.test>"],
    text: "On Monday Owner wrote:\n> Is Tuesday best?\nFriday is confirmed.\n> Is it remote?\nWe will meet online."),
    folder: "INBOX")
  try await drain()
  let answered = try #require(try await client.repository.message(answer))
  #expect(try await client.repository.cachedMailSummaries(for: answered).message == "Friday is confirmed. We will meet online.")
  let routedID = try await add(RemoteMessage(uid: 6, subject: "Interview confirmation", sender: "maya@example.test",
    date: .now, messageID: "<routed@example.test>", text: "Please confirm the interview. private-fixture"), folder: "INBOX")
  try await drain()
  let routed = try #require(try await client.repository.message(routedID))
  #expect(try await client.repository.cachedMailSummaries(for: routed).message == "Requests confirmation for the interview.")
  #expect(await codex.sends == 1)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"] != nil))
func threadPriorityWakesIdleWorkerAndTakesNextTurnWhenBusy() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment.schedulesBackgroundWork = false
  try await client.perform(.start)
  let cache = try #require(ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"])
  let installed = EmbeddedModel(directory: URL(fileURLWithPath: cache).appending(path: "Models"))
  try #require(await installed.installed())
  let gates = (0..<4).map { _ in AsyncStream<Void>.makeStream() }
  defer { for gate in gates { gate.continuation.finish() } }
  let local = MailSummaryInference(generationGates: gates.map(\.stream))
  client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "Worker"),
    embedded: installed, local: local, cloud: OpenAIAnalysis())
  var account = AccountSettings()
  account.address = "owner@example.test"
  account.mode = .local
  try await client.storeAccount(account)
  let accountID = try #require(UUID(uuidString: account.id))
  func add(_ uid: UInt32, subject: String, replyTo: UInt32? = nil, historical: Bool = true) async throws -> String {
    let remote = RemoteMessage(uid: uid, subject: subject, sender: "maya@example.test", to: [account.address],
      date: Date(timeIntervalSince1970: TimeInterval(uid)), messageID: "<m\(uid)@example.test>",
      references: replyTo.map { ["<m\($0)@example.test>"] } ?? [], text: "Discussion \(uid).")
    return try await client.cache(remote, in: MailLocation(accountID, "INBOX", 1, uid), body: true, historical: historical)
  }
  let first = try await add(1, subject: "Schedule")
  _ = try await add(2, subject: "Schedule", replyTo: 1)
  let second = try await add(3, subject: "Interview")
  _ = try await add(4, subject: "Interview", replyTo: 3)
  func awaitRequest(_ count: Int) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while await local.requests.count < count, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    try #require(await local.requests.count == count)
  }
  // The explicit action must wake analysis even though the archive timer never runs here.
  try await client.perform(.open(first))
  try await client.perform(.prioritizeThreadSummaries(first))
  try await awaitRequest(1)
  #expect(client.state.threadSummaryProgress?.phase == .generating)
  #expect(client.state.threadSummaryProgress?.total == 2)
  _ = try await add(5, subject: "Fresh arrival", historical: false)
  try await client.perform(.open(second))
  #expect(client.state.threadSummaryProgress?.phase == .queued(ahead: nil))
  try await client.perform(.prioritizeThreadSummaries(second))
  #expect(client.state.threadSummaryProgress?.phase == .queued(ahead: 0))
  try await client.perform(.open(first))
  #expect(client.state.threadSummaryProgress?.phase == .generating)
  gates[0].continuation.finish()
  try await awaitRequest(2)
  #expect(client.state.threadSummaryProgress?.phase == .queued(ahead: 2))
  #expect(client.state.threadSummaryProgress?.completed == 1)
  gates[1].continuation.finish()
  try await awaitRequest(3)
  #expect(client.state.threadSummaryProgress?.phase == .queued(ahead: 1))
  gates[2].continuation.finish()
  try await awaitRequest(4)
  #expect(client.state.threadSummaryProgress?.phase == .generating)
  gates[3].continuation.finish()
  let finishDeadline = ContinuousClock.now.advanced(by: .seconds(10))
  while client.analyzing, ContinuousClock.now < finishDeadline {
    try await Task.sleep(for: .milliseconds(20))
  }
  #expect(!client.analyzing)
  #expect(client.state.threadSummaryProgress?.phase == .complete)
  #expect(client.state.threadSummaryProgress?.completed == 2)
  let order = await local.requests.compactMap { $0.messages.first?.subject }
  #expect(order == ["Schedule", "Interview", "Interview", "Schedule", "Fresh arrival"])
  #expect(client.state.conversation.count == 2 && client.state.conversation.allSatisfy { $0.savedMessageSummary != nil })
  await #expect(throws: CancellationError.self) { try await client.perform(.prioritizeThreadSummaries(first)) }
}

@Test func compactMessageRecaps() {
  #expect(MailRecap.compact("Friday is confirmed.\nPlease bring the portfolio.\nA third detail.") ==
          "Friday is confirmed. Please bring the portfolio.")
  let long = "Additional " + String(repeating: "detail ", count: 60)
  #expect(MailRecap.compact("Friday is confirmed. " + long) == "Friday is confirmed.")
  #expect(MailRecap.compact(long).count <= 240)
}

@MainActor @Test
func threadSummaryProgressSurvivesCancellationRetryAndNewMail() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment.schedulesBackgroundWork = false
  try await client.perform(.start)
  let gate = AsyncStream<Void>.makeStream()
  defer { gate.continuation.finish() }
  let local = MailSummaryInference(generationGates: [gate.stream])
  client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "Worker"),
    embedded: EmbeddedModel(directory: directory), local: local, cloud: OpenAIAnalysis())
  var account = AccountSettings()
  account.address = "owner@example.test"
  account.mode = .local
  try await client.storeAccount(account)
  let uuid = try #require(UUID(uuidString: account.id))
  let anchor = try await client.cache(RemoteMessage(uid: 1, subject: "Interview", sender: "maya@example.test",
    date: .now, messageID: "<first@example.test>", text: "private-fixture"),
    in: MailLocation(uuid, "INBOX", 1, 1), body: true, historical: true)
  try await client.perform(.open(anchor))
  #expect(client.state.threadSummaryProgress?.phase == .waitingForModel)

  // Drive the injected model directly to test both exits without downloading model weights.
  #expect(try await client.repository.promoteMailSummaries(for: anchor, held: false) == 1)
  await client.updateSummaryModelAvailability(true)
  let work = try #require(try await client.repository.nextPromotedMailSummary(now: .now, cachedOnly: true))
  let attempt = Task { try await client.processMailSummary(work) }
  let deadline = ContinuousClock.now.advanced(by: .seconds(10))
  while await local.requests.isEmpty, ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(20))
  }
  try #require(await local.requests.count == 1)
  #expect(client.state.threadSummaryProgress?.phase == .generating)
  attempt.cancel()
  await #expect(throws: CancellationError.self) { try await attempt.value }
  #expect(client.state.threadSummaryProgress?.phase == .queued(ahead: 0))
  // The fake returns an uncertain local recap, which schedules the normal retry.
  try await client.processMailSummary(work)
  let progress = try #require(client.state.threadSummaryProgress)
  guard case .retry(let date) = progress.phase else { Issue.record("Missing retry deadline"); return }
  #expect(date > Date() && progress.completed == 0 && progress.prioritized)
  _ = try await client.cache(RemoteMessage(uid: 2, subject: "Re: Interview", sender: "maya@example.test",
    date: .now, messageID: "<reply@example.test>", references: ["<first@example.test>"], text: "Friday works."),
    in: MailLocation(uuid, "INBOX", 1, 2), body: true, historical: false)
  try await client.refreshConversation(anchorID: anchor, listRequest: client.listGeneration)
  let partial = try #require(client.state.threadSummaryProgress)
  #expect(partial.total == 2 && partial.prioritized && partial.hasUnprioritized)
}
