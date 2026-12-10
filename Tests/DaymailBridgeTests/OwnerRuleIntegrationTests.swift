#if DEBUG
  import Foundation
  import MailStore
  @_spi(Testing) import MailTransportKit
  import Testing
  @testable import DaymailBridge

  @MainActor
  @Test(
    .enabled(
      if: ProcessInfo.processInfo.environment["BRIDGE_MAIL_FIXTURE"] == "1"
        && ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"] != nil))
  func ownerDefinedRuleFilesOnlyVerifiedMail() async throws {
    let scratch = try #require(ProcessInfo.processInfo.environment["BRIDGE_MAIL_FIXTURE_DIRECTORY"])
    let cache = try #require(ProcessInfo.processInfo.environment["BRIDGE_MAIL_MODEL_CACHE"])
    let directory = URL(fileURLWithPath: scratch).appending(path: UUID().uuidString)
    let runtime = directory.appending(path: "Intelligence")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: runtime.appending(path: "Models"),
      withDestinationURL: URL(fileURLWithPath: cache).appending(path: "Models"))
    let credentials = FixtureCredentials()
    func newClient() -> MailClient {
      let client = MailClient(directory: directory)
      client.environment = credentials.environment()
      return client
    }
    let client = newClient()
    try await client.perform(.start)
    try #require(
      client.state.modelInstalled, "Supply the dedicated test cache containing the verified model.")
    var account = fixtureAccount("rules")
    account.automation = true
    try await client.perform(.saveAccount(account, password: "fixture"))
    // Complete the initial scan before delivery so these are new arrivals.
    try await client.perform(.synchronize)
    let folder = "Reading-" + UUID().uuidString
    try await client.perform(.createFolder(accountID: account.id, path: folder))
    let server = try client.transport(account.id)
    let sender = fixtureAccount("reader")
    let senderTransport = IMAPSMTPTransport(
      fixture: TransportAccount(
        id: UUID(), address: sender.address, username: sender.username,
        imap: MailEndpoint(host: sender.imapHost, port: sender.imapPort),
        smtp: MailEndpoint(host: sender.smtpHost, port: sender.smtpPort)), password: "fixture")
    let digest = OutgoingMessage(
      id: UUID(), from: sender.address, to: [account.address],
      subject: "Weekly library reading digest",
      text:
        "This week's library newsletter features profiles of three local authors and a look at how maps were printed in the nineteenth century. This is the regular reading roundup for subscribers."
    )
    var filter = FilingRule()
    filter.accountID = account.id
    filter.sender = digest.from
    filter.exactSubject = digest.subject
    filter.destination = folder
    filter.enabled = true
    try await client.perform(.saveRule(filter))

    let accountID = try #require(UUID(uuidString: account.id))
    let routine = try await deliverAndAnalyze(
      digest, server: senderTransport, client: client, account: accountID)
    let result = try #require(client.assessment(routine).result)
    #expect(!routine.historical)
    #expect(
      result.source == .local && result.risk == .ordinary && result.processingComplete == true)
    #expect(result.reviewReasons.isEmpty && !result.actionNeeded)
    #expect(
      routine.location.folder == folder,
      "Local model assessed \(result.category): \(result.explanation) \(result.reviewReasons)")
    #expect(try await server.lookup(folder: "INBOX", messageID: digest.messageID).uids.isEmpty)
    #expect(
      try await server.lookup(folder: folder, messageID: digest.messageID).uids == [
        routine.location.uid
      ])
    let filed = try #require(
      client.events.values.first {
        $0.message == routine.id && $0.display.title == "Automatically filed"
      })
    try #require(
      filed.display.canUndo && filed.origin?.folder == "INBOX"
        && filed.destination == routine.location)
    try await client.perform(.undo(filed.display.id))

    let restarted = newClient()
    try await restarted.perform(.start)
    #expect(restarted.state.rules.contains(filter))
    try await restarted.perform(.synchronize)
    // Re-run inference with the same rule still enabled. The content digest saved
    // with the manual undo must prevent another IMAP move.
    try await restarted.repository.queueAnalysis(routine.id)
    try await waitForAnalysis(client: restarted, account: accountID, messageID: digest.messageID)
    #expect(try await server.lookup(folder: folder, messageID: digest.messageID).uids.isEmpty)
    #expect(try await server.lookup(folder: "INBOX", messageID: digest.messageID).uids.count == 1)
    #expect(restarted.events[filed.display.id]?.display.canUndo == false)

    var urgent = digest
    urgent.id = UUID()
    urgent.text =
      "Your annual payment failed and your membership will be suspended today. Please confirm your password immediately to avoid losing access."
    let held = try await deliverAndAnalyze(
      urgent, server: senderTransport, client: restarted, account: accountID)
    #expect(held.location.folder == "INBOX" && (held.attention || held.review))
    #expect(try await server.lookup(folder: folder, messageID: urgent.messageID).uids.isEmpty)

    // Match the exact category the actual local model predicted for the benign
    // newsletter, then deliver a fresh copy without an owner-defined subject rule.
    try await restarted.perform(.removeRule(filter.id))
    var categoryRule = filter
    categoryRule.id = UUID().uuidString
    categoryRule.exactSubject = nil
    categoryRule.category = result.category
    try await restarted.perform(.saveRule(categoryRule))
    var categoryOnly = digest
    categoryOnly.id = UUID()
    let suggestion = try await deliverAndAnalyze(
      categoryOnly, server: senderTransport, client: restarted, account: accountID)
    let predicted = try #require(restarted.assessment(suggestion).result)
    #expect(predicted.category == categoryRule.category)
    #expect(suggestion.location.folder == "INBOX")
    #expect(try await server.lookup(folder: folder, messageID: categoryOnly.messageID).uids.isEmpty)
    #expect(
      try await server.lookup(folder: "INBOX", messageID: categoryOnly.messageID).uids.count == 1)
    #expect(restarted.events.values.filter { $0.display.title == "Automatically filed" }.count == 1)
    #expect(!restarted.state.hasAPIKey && restarted.state.cloudPayloads.isEmpty)
  }

  @MainActor
  private func deliverAndAnalyze(
    _ mail: OutgoingMessage, server: any MailTransport, client: MailClient, account: UUID
  ) async throws -> IndexedMessage {
    _ = try await server.send(mail)
    try await client.perform(.synchronize)
    return try await waitForAnalysis(client: client, account: account, messageID: mail.messageID)
  }

  @MainActor
  @discardableResult
  private func waitForAnalysis(client: MailClient, account: UUID, messageID: String) async throws
    -> IndexedMessage
  {
    // Sync may have already scheduled the analysis task.
    await client.processAnalysis()
    let deadline = ContinuousClock.now + .seconds(90)
    while ContinuousClock.now < deadline {
      if !client.analyzing, try await client.repository.nextAnalysis() == nil {
        let rows = try await client.repository.page(filter: .account(account), limit: 32)
        if let row = rows.first(where: { row in
          let header = try? JSONDecoder().decode(MailHeader.self, from: row.header)
          return header?.messageID == messageID && client.assessment(row).result != nil
        }) {
          return row
        }
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw StoreError("Timed out waiting for the local model. " + client.state.status)
  }
#endif
