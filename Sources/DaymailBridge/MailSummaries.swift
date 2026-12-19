import Foundation
import MailIntelligence
import MailStore

public enum MailRecap {
  /// New and previously saved per-message summaries use the same short reading length.
  public static func compact(_ text: String) -> String {
    let paragraph = text.prefix(2_000).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !paragraph.isEmpty else { return "" }
    let limit = 240
    var sentences: [String] = []
    paragraph.enumerateSubstrings(in: paragraph.startIndex..., options: .bySentences) { _, range, _, stop in
      let sentence = paragraph[range].trimmingCharacters(in: .whitespaces)
      guard !sentence.isEmpty else { return }
      if let first = sentences.first {
        if first.count + 1 + sentence.count <= limit { sentences.append(sentence) }
        stop = true
      } else {
        sentences.append(sentence)
        stop = sentence.count >= limit
      }
    }
    let result = sentences.isEmpty ? paragraph : sentences.joined(separator: " ")
    guard result.count > limit else { return result }
    let prefix = result.prefix(limit - 1)
    let cut = prefix.lastIndex(of: " ") ?? prefix.endIndex
    return String(prefix[..<cut]) + "…"
  }
}

extension IndexedMessage {
  var readerConversationID: String {
    location.account.uuidString + (isAnnoyanceHeld ? "/held/" : "/mail/") + thread
  }
}

extension MailClient {
  /// Read on selection or a queue transition. Scrolling between messages never calls this.
  func refreshThreadSummaryProgress() async {
    guard let anchor = state.selected, selectionRequest == anchor.id else { return }
    summaryProgressGeneration &+= 1
    let generation = summaryProgressGeneration
    let snapshot = try? await repository.mailSummaryQueueProgress(for: anchor.id, held: anchor.isAnnoyanceHeld,
      now: Date(), cachedOnly: syncing)
    guard generation == summaryProgressGeneration, selectionRequest == anchor.id,
          state.selected?.conversationID == anchor.conversationID else { return }
    let progress = snapshot.map { queue -> ThreadSummaryProgress in
      let phase: ThreadSummaryProgress.Phase
      if queue.ready == queue.total { phase = .complete }
      else if activeSummaryConversationID == anchor.conversationID { phase = .generating }
      else if !state.modelInstalled { phase = .waitingForModel }
      else if let retryAt = queue.retryAt { phase = .retry(retryAt) }
      else if summaryWorkerPaused || (syncing && queue.promoted == queue.total - queue.ready && queue.ahead == nil) {
        phase = .paused
      }
      else { phase = .queued(ahead: queue.ahead) }
      return ThreadSummaryProgress(conversationID: anchor.conversationID, completed: queue.ready,
        total: queue.total, promoted: queue.promoted, phase: phase)
    }
    if progress != state.threadSummaryProgress { state.threadSummaryProgress = progress }
  }

  func updateSummaryModelAvailability(_ installed: Bool) async {
    guard state.modelInstalled != installed else { return }
    state.modelInstalled = installed
    await refreshThreadSummaryProgress()
  }

  func setSummaryWorkerPaused(_ paused: Bool) async {
    guard summaryWorkerPaused != paused else { return }
    summaryWorkerPaused = paused
    await refreshThreadSummaryProgress()
  }

  /// Mail summaries are prepared off the UI path. The store checks source revisions again on completion.
  func processMailSummary(_ work: MailSummaryWork) async throws {
    guard case .message(let job) = work else { return try await generateMailSummary(work) }
    do {
      try await generateMailSummary(work)
    } catch {
      await finishedMessageSummary(in: job.message.readerConversationID)
      throw error
    }
    await finishedMessageSummary(in: job.message.readerConversationID)
  }

  private func finishedMessageSummary(in conversationID: String) async {
    activeSummaryConversationID = nil
    if state.selected?.conversationID == conversationID || state.threadSummaryProgress?.prioritized == true {
      await refreshThreadSummaryProgress()
    }
  }

  private func generateMailSummary(_ work: MailSummaryWork) async throws {
    let accountID = work.account.uuidString
    guard let settings = accounts[accountID]?.settings else {
      try await repository.deferMailSummary(work, until: Date().addingTimeInterval(15 * 60))
      return
    }
    let route = aiSettings(for: [accountID])
    let stillCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
      guard let self, let current = self.accounts[accountID]?.settings,
            current.summaryBasePrompt == settings.summaryBasePrompt else { return false }
      let active = self.aiSettings(for: [accountID])
      return active.mode == route.mode && (route.mode != .hybrid || active.cloudModel == route.cloudModel)
    }
    do {
      let summary: String
      var localNote: LocalMailNote?
      let member: IndexedMessage?
      switch work {
      case .message(let job):
        member = job.message
        guard let sources = try await backgroundSummaryEvidence([job.message], settings: settings), stillCurrent() else { return }
        activeSummaryConversationID = job.message.readerConversationID
        if state.selected?.conversationID == activeSummaryConversationID {
          await refreshThreadSummaryProgress()
          try Task.checkCancellation()
          guard stillCurrent() else { return }
        }
        let value = try await intelligence.prepareMailSummaryWithSource(sources, basePrompt: settings.summaryBasePrompt,
          settings: route, apiKey: apiKey(for: route), authorizeCloud: authorization([accountID], for: route, validWhen: stillCurrent))
        summary = MailRecap.compact(value.text)
        if value.source == .local, let evidence = sources.first, !evidence.incomplete,
           !ConversationQuoteText.isForward(subject: evidence.subject),
           !job.message.isConversationSent, dotGrants[accountID] != nil {
          localNote = LocalMailNote(summary: summary, authoredText: evidence.body, subject: evidence.subject,
                                    revision: settings.analysisRevision)
        }
      case .conversation(let job):
        member = job.messages.last
        if let single = job.singleMessageSummary {
          summary = single
        } else {
          guard let sources = try await backgroundSummaryEvidence(job.messages, settings: settings) else { return }
          let value = try await intelligence.prepareMailSummary(sources, basePrompt: settings.summaryBasePrompt)
          summary = job.hasEarlierMessages ? value + "\nBased on the latest \(job.messages.count) messages." : value
        }
      }
      try Task.checkCancellation()
      guard stillCurrent() else { return }
      let saved = try await repository.finishMailSummary(work, summary: summary, localNote: localNote)
      if saved { diagnose("Mail summary saved", account: accountID, item: member?.id) }
      if saved,
         stillCurrent(),
         state.selected == nil || state.selected?.conversationID == member?.readerConversationID {
        state.mailSummaryRevision &+= 1
        if case .message(let job) = work { publishMessageSummary(summary, for: job.message) }
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      diagnose("Mail summary", "Deferred for retry", account: accountID, error: error)
      guard stillCurrent() else { return }
      try await repository.deferMailSummary(work, until: Date().addingTimeInterval(15 * 60))
    }
  }

  private func backgroundSummaryEvidence(_ rows: [IndexedMessage], settings: AccountSettings) async throws -> [MessageEvidence]? {
    var sources: [MessageEvidence] = []
    for row in rows {
      try Task.checkCancellation()
      let remote = try await hydrate(row)
      // Fetching a missing body changes its revision. Take a new job before using it.
      guard row.complete else { return nil }
      var source = await Task.detached(priority: .utility) {
        var mail = remote
        if rows.count == 1, !ConversationQuoteText.isForward(subject: mail.subject) {
          mail.text = ConversationQuoteText.authoredExcerpt(in: String(mail.text.prefix(16_000)))
        }
        return Self.evidence(mail, id: row.id, trustedService: settings.trustedAuthService)
      }.value
      source.replyAuthor = row.isConversationSent ? .owner : .correspondent
      sources.append(source)
    }
    return sources
  }
}
