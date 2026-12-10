#if DEBUG
import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge

private actor FixtureUnsubscribeBrowser: UnsubscribeBrowsing {
  var automatic: [URL] = []
  var manual: [URL] = []
  var recipients: [String] = []
  let answer: UnsubscribeBrowserResult
  init(_ answer: UnsubscribeBrowserResult) { self.answer = answer }

  func unsubscribe(url: URL, recipient: String, allowCodex: Bool) -> UnsubscribeBrowserResult {
    #expect(allowCodex)
    automatic.append(url)
    recipients.append(recipient)
    return answer
  }
  func finish(url: URL, recipient: String) -> UnsubscribeBrowserResult {
    manual.append(url)
    return .confirmed(allMarketing: true)
  }
}

@MainActor
private struct UnsubscribeFixture {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let settings = fixtureAccount("subscribed")
  let sender = "Weekly Studio <news@studio.example>"
  let browser: FixtureUnsubscribeBrowser
  init(_ answer: UnsubscribeBrowserResult = .requested) { browser = FixtureUnsubscribeBrowser(answer) }

  func client() async throws -> MailClient {
    let client = MailClient(directory: directory)
    var environment = FixtureCredentials().environment()
    environment.unsubscribeBrowser = browser
    environment.postUnsubscribe = { _ in
      Issue.record("Unexpected real one-click dispatch")
      throw OneClickError.unavailable
    }
    client.environment = environment
    try await client.perform(.start)
    try await client.storeAccount(settings)
    return client
  }

  func message(_ uid: UInt32, from: String? = nil, to: String? = nil, list: String? = "weekly.studio.example",
               subject: String = "Studio Weekly", text: String = "Read this week’s issue.",
               extra: String = "", refs: [String] = []) -> RemoteMessage {
    let from = from ?? sender, to = to ?? settings.address
    var fields = ["From: " + from, "To: " + to, "Subject: " + subject]
    if let list { fields.append("List-ID: <" + list + ">") }
    if !extra.isEmpty { fields.append(extra) }
    return RemoteMessage(uid: uid, subject: subject, sender: from, to: [to], date: Date(),
      messageID: "<fixture-\(uid)@studio.example>", references: refs, text: text,
      raw: Data((fields.joined(separator: "\r\n") + "\r\n\r\n" + text).utf8))
  }

  func cache(_ remote: RemoteMessage, client: MailClient, account: String? = nil) async throws -> String {
    let uuid = try #require(UUID(uuidString: account ?? settings.id))
    return try await client.cache(remote, in: MailLocation(uuid, "INBOX", 1, remote.uid), body: true, historical: false)
  }

  func wait(_ client: MailClient) async {
    while let task = client.unsubscribeTasks.values.first { await task.value }
  }
}

@MainActor @Test
func localOnlyClickQuietsTheCompanyAndFinishesManualStepWithoutReplayingOnRestart() async throws {
  let f = UnsubscribeFixture(.needsUser("The publisher requires a login."))
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let client = try await f.client()
  let target = "https://studio.example/preferences/fixture-token"
  var remote = f.message(1)
  remote.htmlBody = "<a href=\"\(target)\">Manage email preferences</a>"
  let id = try await f.cache(remote, client: client)
  try await client.perform(.open(id))
  #expect(client.state.selected?.unsubscribeAvailable == true)
  async let first: Void = client.perform(.unsubscribe(id))
  async let second: Void = client.perform(.unsubscribe(id))
  _ = try await (first, second)
  await f.wait(client)
  #expect(try await client.required(id).isAnnoyanceHeld)
  #expect(client.state.annoyanceRules.map(\.value) == ["studio.example"])
  #expect(client.state.selected == nil)
  let job = try #require(client.state.unsubscribeJobs.first)
  #expect(client.state.unsubscribeJobs.count == 1 && job.phase == .needsUser)
  #expect(await f.browser.recipients == [f.settings.address])
  #expect(client.state.cloudPayloads.isEmpty)
  let otherIssue = try await f.cache(f.message(2, extra: "List-Unsubscribe: <\(target)>"), client: client)
  try await client.perform(.unsubscribe(otherIssue))
  #expect(await f.browser.automatic.count == 1)
  let reopened = try await f.client()
  try await reopened.perform(.finishUnsubscribe(job.id))
  await f.wait(reopened)
  #expect(reopened.state.unsubscribeJobs.first?.phase == .confirmed)
  #expect(reopened.state.unsubscribeJobs.first?.confirmedAllMarketing == true)
  #expect(await f.browser.manual.count == 1)
  let restored = try await f.client()
  restored.resumeQueuedUnsubscribes()
  await f.wait(restored)
  #expect(restored.state.unsubscribeJobs.first?.phase == .confirmed)
  #expect(await f.browser.automatic.count == 1)
}

@MainActor @Test
func heldPublisherConfirmationNeedsTheMatchingAccountSenderAndList() async throws {
  let f = UnsubscribeFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let client = try await f.client()
  let id = try await f.cache(f.message(1, extra: "List-Unsubscribe: <https://studio.example/remove>"), client: client)
  try await client.perform(.unsubscribe(id))
  await f.wait(client)
  let other = fixtureAccount("unrelated")
  try await client.storeAccount(other)
  let subject = "You have been unsubscribed"
  _ = try await f.cache(f.message(2, from: "news@unrelated.example", subject: subject), client: client)
  _ = try await f.cache(f.message(3, to: other.address, subject: subject), client: client)
  _ = try await f.cache(f.message(4, list: "other.studio.example", subject: subject), client: client)
  _ = try await f.cache(f.message(5, subject: subject), client: client, account: other.id)
  var authenticatedAccount = f.settings
  authenticatedAccount.trustedAuthService = "mx.example"
  try await client.storeAccount(authenticatedAccount)
  _ = try await f.cache(f.message(10, from: "deals@studio.example", list: nil, subject: subject,
    extra: "Authentication-Results: mx.example; dmarc=pass"), client: client)
  #expect(client.state.unsubscribeJobs.first?.phase == .requested)
  let confirmation = try await f.cache(f.message(6, subject: subject), client: client)
  #expect(try await client.required(confirmation).isAnnoyanceHeld)
  #expect(client.state.unsubscribeJobs.first?.phase == .confirmed)
  #expect(client.state.unsubscribeJobs.first?.confirmedAllMarketing == false)
  #expect(await f.browser.automatic.count == 1)
}

@MainActor @Test
func confirmationLinkFromMatchingPublisherIsFollowedOnlyOnce() async throws {
  let f = UnsubscribeFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let client = try await f.client()
  let id = try await f.cache(f.message(1, extra: "List-Unsubscribe: <https://studio.example/start>"), client: client)
  try await client.perform(.unsubscribe(id))
  await f.wait(client)
  let subject = "Confirm your unsubscription"
  var response = f.message(2, subject: subject)
  response.htmlBody = "<a href=\"https://studio.example/confirm/token\">Confirm unsubscribe</a>"
  _ = try await f.cache(response, client: client)
  await f.wait(client)
  _ = try await f.cache(response, client: client)
  await f.wait(client)
  #expect(await f.browser.automatic.map(\.path) == ["/start", "/confirm/token"])
  #expect(client.state.unsubscribeJobs.first?.phase == .requested)
  #expect(client.state.unsubscribeJobs.first?.confirmationLinkUsed == true)
}

@MainActor @Test(arguments: [false, true])
func interruptedWebSubmissionFindsCachedConfirmationWithoutReposting(afterMail: Bool) async throws {
  let f = UnsubscribeFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let client = try await f.client()
  let id = try await f.cache(f.message(1, extra: "List-Unsubscribe: <https://studio.example/remove>"), client: client)
  let sender = "news@studio.example"
  let rule = try UnsubscribeJob.companyRule(from: sender)
  var interrupted = UnsubscribeJob(accountID: f.settings.id, messageID: id, sender: sender, rule: rule, listID: "weekly.studio.example")
  interrupted.outboxID = afterMail ? interrupted.id : nil
  interrupted.phase = .working
  interrupted.awaitingPublisher = true
  interrupted.recipient = f.settings.address
  try await client.repository.addAnnoyanceRule(rule, recording: JournalChange(put: interrupted, bucket: "unsubscribe", key: interrupted.id))
  // Simulate exit between saving an incoming body and evaluating it against the pending job.
  let receipt = try await f.cache(f.message(2, subject: "Unsubscribe confirmed"), client: client)
  let location = try await client.required(receipt).location
  try await client.repository.put(location, bucket: "unsubscribe-receipt", key: client.receiptKey(location))
  let resumed = try await f.client()
  #expect(resumed.state.unsubscribeJobs.first?.phase == .needsUser)
  await resumed.recoverUnsubscribeConfirmations()
  #expect(resumed.state.unsubscribeJobs.first?.phase == .confirmed)
  #expect(await f.browser.automatic.isEmpty)
}

@MainActor @Test
func warningAndUnusableNewsletterStillApplyLocalRule() async throws {
  let f = UnsubscribeFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let client = try await f.client()
  let missing = try await f.cache(f.message(1), client: client)
  try await client.perform(.unsubscribe(missing))
  await f.wait(client)
  #expect(client.state.unsubscribeJobs.first?.phase == .needsUser)
  let flagged = try await f.cache(f.message(2, list: "separate.studio.example",
    extra: "List-Unsubscribe: <https://studio.example/remove>"), client: client)
  try await client.perform(.correct(flagged, attention: false, review: true))
  try await client.perform(.unsubscribe(flagged))
  await f.wait(client)
  #expect(client.state.unsubscribeJobs.count == 2)
  #expect(client.state.unsubscribeJobs.allSatisfy { $0.phase == .needsUser && $0.handoffURL == nil })
  #expect(try await client.required(flagged).isAnnoyanceHeld)
  #expect(await f.browser.automatic.isEmpty)
}
@MainActor @Test
func sameFooterOnTwoIssuesSharesOneRequestAndAmbiguousAuthorHasNoAction() async throws {
  let f = UnsubscribeFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let client = try await f.client()
  for uid: UInt32 in [1, 2] {
    var issue = f.message(uid, list: nil)
    issue.htmlBody = "<a href='https://studio.example/leave/fixture'>Unsubscribe</a>"
    let id = try await f.cache(issue, client: client)
    try await client.perform(.unsubscribe(id))
    await f.wait(client)
  }
  #expect(client.state.unsubscribeJobs.count == 1)
  #expect(await f.browser.automatic.count == 1)
  let ambiguous = try await f.cache(f.message(3, extra: "From: other@studio.example"), client: client)
  await #expect(throws: StoreError.self) { try await client.perform(.unsubscribe(ambiguous)) }
}

private actor FixtureOneClick {
  var submitted: [URL] = []
  func submit(_ url: URL) throws {
    submitted.append(url)
    throw OneClickError.uncertain
  }
}

@MainActor @Test
func ambiguousNativePostDoesNotFallBackOrResendAndCanStillReceiveConfirmation() async throws {
  let f = UnsubscribeFixture()
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let client = try await f.client()
  var account = f.settings
  account.trustedAuthService = "mx.example"
  try await client.storeAccount(account)
  let sink = FixtureOneClick()
  client.environment.postUnsubscribe = { url in try await sink.submit(url) }
  let fields = [
    "List-Unsubscribe: <https://studio.example/one-click>",
    "List-Unsubscribe-Post: List-Unsubscribe=One-Click",
    "DKIM-Signature: v=1; d=studio.example; s=dispatch; b=ABCDEFGHone; h=From:List-Unsubscribe:List-Unsubscribe-Post",
    "Authentication-Results: mx.example; dkim=pass header.d=studio.example header.s=dispatch header.b=ABCDEFGH"
  ].joined(separator: "\r\n")
  var message = f.message(1, extra: fields)
  message.htmlBody = "<a href='https://studio.example/manage'>Manage email preferences</a>"
  let id = try await f.cache(message, client: client)
  try await client.perform(.unsubscribe(id))
  await f.wait(client)
  try await client.perform(.unsubscribe(id))
  await f.wait(client)
  #expect(client.state.unsubscribeJobs.first?.phase == .needsUser)
  #expect(await sink.submitted.map(\.path) == ["/one-click"])
  #expect(await f.browser.automatic.isEmpty)
  _ = try await f.cache(f.message(2, subject: "Unsubscribe confirmed"), client: client)
  #expect(client.state.unsubscribeJobs.first?.phase == .confirmed)
}

@MainActor @Test
func definitivelyRejectedEmailCanResumeThroughThePublishedWebsite() async throws {
  let f = UnsubscribeFixture(.confirmed(allMarketing: false))
  defer { try? FileManager.default.removeItem(at: f.directory) }
  let client = try await f.client()
  let message = f.message(1, extra: "List-Unsubscribe: <mailto:leave@studio.example>, <https://studio.example/preferences>")
  let id = try await f.cache(message, client: client)
  let sender = "news@studio.example"
  let rule = try UnsubscribeJob.companyRule(from: sender)
  var job = UnsubscribeJob(accountID: f.settings.id, messageID: id, sender: sender, rule: rule)
  job.outboxID = job.id
  job.recipient = f.settings.address
  var draft = ComposeDraft()
  draft.id = job.id
  draft.accountID = f.settings.id
  let entry = OutboxEntry(draft: draft, phase: .rejected, note: "Rejected")
  try await client.repository.addAnnoyanceRule(rule, recording: JournalChange(put: job, bucket: "unsubscribe", key: job.id))
  try await client.repository.put(entry, bucket: "outbox", key: job.id)
  let restarted = try await f.client()
  try await restarted.recoverRejectedUnsubscribes()
  await f.wait(restarted)
  #expect(restarted.state.unsubscribeJobs.first?.phase == .confirmed)
  #expect(restarted.entries[job.id] == nil)
  #expect(await f.browser.automatic.count == 1)
}
#endif
