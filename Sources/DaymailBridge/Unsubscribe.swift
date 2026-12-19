import Foundation
import MailIntelligence
import MailStore
import MailTransportKit

extension MailClient {
  func canUnsubscribe(_ row: IndexedMessage, remote: RemoteMessage, options: UnsubscribeOptions) -> Bool {
    let role = folderRole(row.location.folder, account: row.location.account.uuidString)
    guard !["sent", "drafts", "outbox", "trash", "deleted"].contains(role),
          remote.isDraft != true, let from = remote.unsubscribeFrom.flatMap(MailAnnoyanceRule.senderAddress),
          from == MailAnnoyanceRule.senderAddress(remote.sender) else { return false }
    return row.smartTags.contains(.newsletter) || remote.hasMailingListHeaders ||
      options.mail != nil || options.webURL != nil
  }

  private func allowsPublisherContact(_ row: IndexedMessage, remote: RemoteMessage) -> Bool {
    let account = row.location.account.uuidString
    let evidence = Self.evidence(remote, id: row.id, trustedService: accounts[account]?.settings.trustedAuthService)
    return remote.bodyIssue == nil && row.riskBand != .suspicious && row.riskBand != .scam &&
      assessment(row).correction?.review != true && !evidence.hasNegativeSecuritySignal &&
      !["junk", "spam", "trash", "deleted"].contains(folderRole(row.location.folder, account: account)) &&
      SenderRiskPolicy.assess(evidence) == nil
  }

  func restoreUnsubscribeJobs() async throws {
    for var job in try await repository.values(UnsubscribeJob.self, bucket: "unsubscribe") {
      guard accounts[job.accountID] != nil else { continue }
      if job.phase == .working {
        // A web endpoint may have committed even if the app quit before receiving its response.
        job.phase = .needsUser
        job.detail = "The website may already have processed this request. Check the publisher’s response."
        try await repository.put(job, bucket: "unsubscribe", key: job.id)
      }
      unsubscribeJobs[job.id] = job
    }
    refreshUnsubscribeJobs()
  }

  func resumeQueuedUnsubscribes() {
    for job in unsubscribeJobs.values where job.phase == .queued && job.outboxID == nil {
      scheduleUnsubscribe(job.id)
    }
  }

  /// Only a definite rejection can switch a submitted mail command to a web route.
  func recoverRejectedUnsubscribes() async throws {
    for entry in entries.values where entry.phase == .rejected {
      try await continueRejectedUnsubscribe(entry)
    }
  }

  func continueRejectedUnsubscribe(_ entry: OutboxEntry) async throws {
    guard var job = unsubscribeJobs[entry.draft.id], job.phase == .queued, job.outboxID == entry.draft.id,
          let record = try await repository.message(job.messageID),
          let data = try await repository.body(record.id),
          let remote = try? PropertyListDecoder().decode(RemoteMessage.self, from: data),
          let settings = accounts[job.accountID]?.settings else { return }
    let trusted = Set([settings.trustedAuthService].compactMap { $0 })
    guard remote.unsubscribeOptions.webURL != nil || remote.verifiedOneClickURL(trustingAuthenticationServices: trusted) != nil
    else { return }
    job.emailRejected = true
    job.outboxID = nil
    job.detail = "The unsubscribe email was rejected. Trying the publisher’s website."
    try await repository.commit([
      JournalChange(put: job, bucket: "unsubscribe", key: job.id),
      JournalChange(removing: "outbox", key: entry.draft.id),
      JournalChange(removing: "submission", key: entry.draft.id)
    ])
    entries[entry.draft.id] = nil
    unsubscribeJobs[job.id] = job
    refreshState()
    scheduleUnsubscribe(job.id)
  }

  // Journal a plausible receipt before caching its body. A restart can pick up an interrupted
  // check without walking the owner's entire mailbox or contacting a publisher a second time.
  func stageUnsubscribeReceipt(_ message: RemoteMessage, location: MailLocation) async throws -> Bool {
    guard !unsubscribeJobs.isEmpty, let sender = message.unsubscribeFrom.flatMap(MailAnnoyanceRule.senderAddress),
          folderRole(location.folder, account: location.account.uuidString) == "inbox" else { return false }
    let relevant = unsubscribeJobs.values.contains { job in
      guard job.accountID == location.account.uuidString, job.phase != .confirmed,
            job.awaitingPublisher || job.outboxID != nil || unsubscribeTasks[job.id] != nil,
            Int64(message.date.timeIntervalSince1970) >= Int64(job.createdAt.timeIntervalSince1970) else { return false }
      return job.sender == sender || entries[job.id]?.draft.to.lowercased() == sender ||
        (try? MailAnnoyanceRule(kind: job.ruleKind, value: job.ruleValue))?.matches(sender: sender) == true
    }
    guard relevant else { return false }
    let receipt = message.unsubscribeConfirmation
    guard receipt.confirmed || receipt.isRequest else { return false }
    try await repository.put(location, bucket: "unsubscribe-receipt", key: receiptKey(location))
    return true
  }

  func receiptKey(_ location: MailLocation) -> String {
    "\(location.account)/\(location.folder)/\(location.validity)/\(location.uid)"
  }

  func recoverUnsubscribeConfirmations() async {
    do {
      for location in try await repository.values(MailLocation.self, bucket: "unsubscribe-receipt") {
        guard let row = try await repository.byLocation(location), let data = try await repository.body(row.id)
        else {
          try await repository.remove(bucket: "unsubscribe-receipt", key: receiptKey(location))
          continue
        }
        let message = await Task.detached(priority: .utility) {
          try? PropertyListDecoder().decode(RemoteMessage.self, from: data)
        }.value
        if let message {
          try await consumeUnsubscribeReceipt(message, id: row.id, location: location)
        } else {
          try await repository.remove(bucket: "unsubscribe-receipt", key: receiptKey(location))
        }
      }
    } catch {
      diagnose("Unsubscribe confirmation", error: error)
      state.status = "Daymail could not check a cached unsubscribe confirmation."
    }
  }

  func consumeUnsubscribeReceipt(_ message: RemoteMessage, id: String, location: MailLocation) async throws {
    try await checkUnsubscribeConfirmation(message, id: id, account: location.account.uuidString)
    if !deferredUnsubscribeReceipts.values.contains(where: { $0.contains(id) }) {
      try await repository.remove(bucket: "unsubscribe-receipt", key: receiptKey(location))
    }
  }

  private func inspectCachedUnsubscribeReceipt(_ id: String) async throws {
    guard let row = try await repository.message(id), let data = try await repository.body(id) else { return }
    let message = try await Task.detached(priority: .utility) {
      try PropertyListDecoder().decode(RemoteMessage.self, from: data)
    }.value
    try await consumeUnsubscribeReceipt(message, id: id, location: row.location)
  }

  private func finishUnsubscribeTask(_ jobID: String) async {
    unsubscribeTasks[jobID] = nil
    await drainDeferredReceipts(jobID)
    if let job = unsubscribeJobs[jobID], job.emailRejected, job.phase == .queued, job.outboxID == nil {
      scheduleUnsubscribe(job.id)
    }
  }

  private func drainDeferredReceipts(_ jobID: String) async {
    let deferred = deferredUnsubscribeReceipts.removeValue(forKey: jobID) ?? []
    for id in deferred {
      do { try await inspectCachedUnsubscribeReceipt(id) }
      catch {
        diagnose("Unsubscribe confirmation", item: jobID, error: error)
        state.status = "Daymail could not check a cached unsubscribe confirmation."
      }
    }
  }

  func refreshUnsubscribeJobs() {
    state.unsubscribeJobs = unsubscribeJobs.values.map(displayUnsubscribeJob).sorted { $0.createdAt > $1.createdAt }
  }

  private func displayUnsubscribeJob(_ stored: UnsubscribeJob) -> UnsubscribeJob {
    guard stored.phase == .queued, let outbox = stored.outboxID, let entry = entries[outbox] else { return stored }
    var job = stored
    switch entry.phase {
    case .queued:
      job.detail = "Waiting in the receiving account’s Outbox."
    case .submitting, .uncertain:
      job.phase = .needsUser
      job.detail = "Delivery is unverified. Daymail will check for a publisher confirmation."
    case .rejected:
      job.phase = .needsUser
      job.detail = "The receiving account could not send the request. Review its Outbox."
    case .accepted, .savingCopy, .done:
      job.phase = .requested
      job.detail = "Unsubscribe email sent. Waiting for the publisher to confirm."
    }
    return job
  }

  private func saveUnsubscribe(_ job: UnsubscribeJob) async throws {
    try await repository.put(job, bucket: "unsubscribe", key: job.id)
    diagnose("Unsubscribe", job.phase.rawValue, account: job.accountID, item: job.id, failed: job.phase == .failed)
    unsubscribeJobs[job.id] = job
    refreshUnsubscribeJobs()
  }

  func startUnsubscribe(messageID: String) async throws {
    let operation = "unsubscribe-message/" + messageID
    guard operationIDs.insert(operation).inserted else { return }
    defer { operationIDs.remove(operation) }
    let row = try await required(messageID)
    let account = row.location.account.uuidString
    guard let settings = accounts[account]?.settings else { throw StoreError("This account was disconnected.") }
    let remote = try await hydrate(row)
    let options = remote.unsubscribeOptions
    guard canUnsubscribe(row, remote: remote, options: options) else {
      throw StoreError("This message has no newsletter or unsubscribe information.")
    }
    let rule = try UnsubscribeJob.companyRule(from: remote.sender)
    guard let sender = MailAnnoyanceRule.senderAddress(remote.sender) else {
      throw StoreError("Choose a message with one identifiable sender.")
    }
    let routeKey = options.routeKey
    let key = "unsubscribe-list/" + account + "/" + sender + "/" + (options.listID ?? routeKey ?? messageID)
    guard operationIDs.insert(key).inserted else { return }
    defer { operationIDs.remove(key) }
    if var existing = unsubscribeJobs.values.first(where: {
      $0.accountID == account && ($0.messageID == messageID ||
        ($0.sender == sender && (options.listID != nil && $0.listID == options.listID ||
                                 routeKey != nil && $0.routeKey == routeKey)))
    }) {
      guard unsubscribeTasks[existing.id] == nil, !operationIDs.contains("unsubscribe-receipt/" + existing.id) else { return }
      if existing.phase == .failed && existing.outboxID == nil {
        existing.phase = .queued
        existing.detail = "Waiting to unsubscribe."
        try await saveUnsubscribe(existing)
      }
      if existing.phase == .queued, existing.outboxID == nil { scheduleUnsubscribe(existing.id) }
      return
    }

    var job = UnsubscribeJob(accountID: account, messageID: messageID, sender: sender, rule: rule, listID: options.listID)
    job.recipient = settings.address
    job.routeKey = routeKey
    job.confirmationMessageID = remote.messageID
    try await repository.addAnnoyanceRule(rule, recording: JournalChange(put: job, bucket: "unsubscribe", key: job.id))
    diagnose("Unsubscribe", job.phase.rawValue, account: job.accountID, item: job.id, failed: job.phase == .failed)
    unsubscribeJobs[job.id] = job
    refreshUnsubscribeJobs()
    scheduleUnsubscribe(job.id)
    try await refreshAnnoyanceList()
  }

  private func scheduleUnsubscribe(_ id: String) {
    guard unsubscribeTasks[id] == nil else { return }
    unsubscribeTasks[id] = Task {
      do { try await runUnsubscribe(id) }
      catch { await recordUnsubscribeError(id, error: error) }
      await finishUnsubscribeTask(id)
    }
  }

  private func recordUnsubscribeError(_ id: String, error: Error) async {
    diagnose("Unsubscribe request", item: id, error: error)
    guard var job = unsubscribeJobs[id], job.phase != .confirmed else { return }
    if job.phase == .working {
      job.phase = .needsUser
      job.detail = "Submission could not be verified. Daymail will check for a publisher confirmation."
    } else {
      job.phase = .failed
      job.detail = "Daymail could not prepare the request. Retry when the account is available."
    }
    do { try await saveUnsubscribe(job) }
    catch {
      diagnose("Unsubscribe checkpoint", item: id, error: error)
      state.status = "Daymail could not save the unsubscribe status."
    }
  }

  private func runUnsubscribe(_ id: String) async throws {
    guard var job = unsubscribeJobs[id], job.phase == .queued, job.outboxID == nil,
          let account = accounts[job.accountID]?.settings else { return }
    let record = try await required(job.messageID)
    let remote = try await hydrate(record)
    let row = try await required(job.messageID)
    guard account.address.caseInsensitiveCompare(job.recipient) == .orderedSame,
          MailAnnoyanceRule.senderAddress(remote.sender) == job.sender,
          allowsPublisherContact(row, remote: remote) else {
      job.phase = .needsUser
      job.detail = "The company is filtered. The message or account identity needs review before contacting the sender."
      try await saveUnsubscribe(job)
      return
    }

    let options = remote.unsubscribeOptions
    if !job.emailRejected, let mail = options.headerMail {
      try await enqueueUnsubscribe(job, mail: mail)
    } else if let url = remote.verifiedOneClickURL(trustingAuthenticationServices: Set([account.trustedAuthService].compactMap { $0 })) {
      job.phase = .working
      job.detail = "Submitting the publisher’s one-click request."
      job.awaitingPublisher = true
      try await saveUnsubscribe(job)
      do {
        try await environment.postUnsubscribe(url)
      } catch let error as OneClickError {
        diagnose("One-click unsubscribe", account: job.accountID, item: job.id, error: error)
        switch error {
        case .unavailable, .rejected:
          if !job.emailRejected, let mail = options.mail {
            try await enqueueUnsubscribe(job, mail: mail)
            return
          }
          if let web = options.webURL {
            try await browseUnsubscribe(job, url: web, manual: false)
            return
          }
          job.phase = .failed
          job.awaitingPublisher = false
        case .uncertain:
          job.phase = .needsUser
        }
        job.detail = error.localizedDescription
        try await saveUnsubscribe(job)
        return
      }
      job.phase = .requested
      job.detail = "The publisher accepted the one-click request."
      try await saveUnsubscribe(job)
    } else if !job.emailRejected, let mail = options.mail {
      try await enqueueUnsubscribe(job, mail: mail)
    } else if let url = options.webURL {
      try await browseUnsubscribe(job, url: url, manual: false)
    } else {
      job.phase = .needsUser
      job.detail = "The company is filtered. No usable unsubscribe address or website was found."
      try await saveUnsubscribe(job)
    }
  }

  private func enqueueUnsubscribe(_ original: UnsubscribeJob, mail: UnsubscribeMail) async throws {
    var job = original
    var draft = ComposeDraft()
    draft.id = job.id
    draft.accountID = job.accountID
    draft.to = mail.address
    draft.subject = mail.subject
    draft.body = mail.body
    job.outboxID = draft.id
    job.phase = .queued
    try await enqueue(draft, unsubscribe: job)
  }

  func finishUnsubscribe(_ id: String) async throws {
    guard let job = unsubscribeJobs[id], [.needsUser, .failed].contains(job.phase), let url = job.handoffURL,
          unsubscribeTasks[id] == nil, !operationIDs.contains("unsubscribe-receipt/" + id) else { return }
    unsubscribeTasks[id] = Task {
      do { try await browseUnsubscribe(job, url: url, manual: true) }
      catch { await recordUnsubscribeError(id, error: error) }
      await finishUnsubscribeTask(id)
    }
  }

  private func browseUnsubscribe(_ original: UnsubscribeJob, url: URL, manual: Bool) async throws {
    var job = original
    job.handoffURL = url
    job.phase = .working
    job.awaitingPublisher = true
    job.detail = manual ? "Waiting for the browser step." : "Checking the publisher’s unsubscribe page."
    try await saveUnsubscribe(job)
    let browser = environment.unsubscribeBrowser
    let result = manual
      ? await browser.finish(url: url, recipient: job.recipient)
      : await browser.unsubscribe(url: url, recipient: job.recipient, allowCodex: true)
    switch result {
    case .confirmed(let allMarketing):
      job.phase = .confirmed
      job.confirmedAllMarketing = allMarketing
      job.detail = allMarketing ? "The publisher confirmed all marketing emails are off." : "The publisher confirmed removal from this newsletter."
      job.handoffURL = nil
    case .requested:
      job.phase = .requested
      job.detail = "The website received the request. Waiting for confirmation."
      job.handoffURL = nil
    case .needsUser(let reason):
      job.phase = .needsUser
      job.detail = reason
    case .unavailable(let reason):
      job.phase = job.confirmationLinkUsed ? .needsUser : .failed
      job.awaitingPublisher = job.confirmationLinkUsed
      job.detail = reason
    case .failed(let reason):
      job.phase = .needsUser
      job.detail = reason
    }
    try await saveUnsubscribe(job)
  }

  /// Follow only an explicit unsubscribe response to one pending request in this account.
  func checkUnsubscribeConfirmation(_ remote: RemoteMessage, id: String, account: String) async throws {
    for jobID in unsubscribeTasks.keys {
      guard let job = unsubscribeJobs[jobID], job.accountID == account, job.messageID != id,
            remote.date.timeIntervalSince1970.rounded(.down) >= job.createdAt.timeIntervalSince1970.rounded(.down)
      else { continue }
      deferredUnsubscribeReceipts[jobID, default: []].insert(id)
    }
    let candidates = unsubscribeJobs.values.filter { job in
      guard job.accountID == account, job.messageID != id, unsubscribeTasks[job.id] == nil,
            remote.date.timeIntervalSince1970.rounded(.down) >= job.createdAt.timeIntervalSince1970.rounded(.down),
            remote.date <= Date().addingTimeInterval(300) else { return false }
      if let outboxID = job.outboxID, job.phase == .queued {
        return entries[outboxID].map { ![.queued, .rejected].contains($0.phase) } ?? false
      }
      return job.phase == .requested || (job.phase == .needsUser && job.awaitingPublisher)
    }
    guard !candidates.isEmpty else { return }
    let confirmation = remote.unsubscribeConfirmation
    guard confirmation.confirmed || (confirmation.isRequest && confirmation.link != nil),
          let from = remote.unsubscribeFrom.flatMap(MailAnnoyanceRule.senderAddress), from == MailAnnoyanceRule.senderAddress(remote.sender),
          let row = try await repository.message(id),
          allowsPublisherContact(row, remote: remote) else { return }
    let listID = remote.unsubscribeOptions.listID
    let recipients = Set((remote.to + remote.cc).compactMap(MailAnnoyanceRule.senderAddress))
    let trusted = accounts[account]?.settings.trustedAuthService
    let authenticated = remote.securitySignals(trustingAuthenticationServices: Set([trusted].compactMap { $0 })).contains("dmarc:pass")
    func reference(_ value: String) -> String { value.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) }
    let references = Set(remote.references.map(reference))
    let matches = candidates.filter { job in
      guard recipients.contains(job.recipient.lowercased()), listID == nil || job.listID == nil || listID == job.listID else { return false }
      let reply = [job.confirmationMessageID, job.outboxID.flatMap { uuid in
        job.recipient.split(separator: "@").last.map { uuid.lowercased() + "@" + $0 }
      }].compactMap { $0 }.contains { references.contains(reference($0)) }
      let exactSender = from == job.sender || from == entries[job.id]?.draft.to.lowercased()
      let company = (try? MailAnnoyanceRule(kind: job.ruleKind, value: job.ruleValue))?.matches(sender: from) == true
      let sameList = listID != nil && listID == job.listID
      guard exactSender || (company && (reply || (sameList && authenticated))) else { return false }
      if authenticated || reply { return true }
      // Unauthenticated follow-ups may only confirm a positively identified list or return to its own host.
      if sameList, confirmation.confirmed { return true }
      let sameHost = confirmation.link?.host()?.lowercased() == from.split(separator: "@").last.map(String.init)
      return confirmation.isRequest && sameHost && exactSender
    }
    guard matches.count == 1, let candidate = matches.first else { return }
    let lock = "unsubscribe-receipt/" + candidate.id
    guard operationIDs.insert(lock).inserted else {
      deferredUnsubscribeReceipts[candidate.id, default: []].insert(id)
      return
    }
    defer {
      operationIDs.remove(lock)
      if unsubscribeTasks[candidate.id] == nil, deferredUnsubscribeReceipts[candidate.id] != nil {
        Task { await self.drainDeferredReceipts(candidate.id) }
      }
    }
    guard unsubscribeTasks[candidate.id] == nil, var job = unsubscribeJobs[candidate.id],
          job == candidate else { return }
    if confirmation.confirmed {
      job.phase = .confirmed
      job.handoffURL = nil
      job.detail = "The publisher’s email confirmed removal from this newsletter."
      try await saveUnsubscribe(job)
    } else if let url = confirmation.link, !job.confirmationLinkUsed {
      job.confirmationLinkUsed = true
      job.phase = .working
      job.handoffURL = url
      job.detail = "Following the publisher’s confirmation request."
      try await saveUnsubscribe(job)
      let pending = job
      unsubscribeTasks[job.id] = Task {
        do { try await browseUnsubscribe(pending, url: url, manual: false) }
        catch { await recordUnsubscribeError(pending.id, error: error) }
        await finishUnsubscribeTask(pending.id)
      }
    }
  }
}
