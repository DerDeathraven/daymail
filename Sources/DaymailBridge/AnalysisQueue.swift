import Foundation
import MailIntelligence
import MailStore
import MailTransportKit

private enum AnalysisReason { case arrival, requested, archive }
private enum AnalysisOutcome {
  case completed, unchanged, deferred(message: String, savedProvisional: Bool)
}

extension MailClient {
  func analysisRevision(for account: String) -> String {
    accounts[account]?.settings.analysisRevision ?? AnalysisPromptVersion.current
  }

  func accountArchiveCandidates(limit: Int, cachedOnly: Bool) async throws -> [IndexedMessage] {
    var rows: [IndexedMessage] = []
    for id in accounts.keys.sorted() {
      guard let account = UUID(uuidString: id) else { continue }
      rows += try await repository.archiveCandidates(currentRevision: analysisRevision(for: id), account: account,
                                                      limit: limit, cachedOnly: cachedOnly)
    }
    return Array(rows.sorted { $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp > $1.timestamp }.prefix(limit))
  }

  /// One model consumer. Explicit requests and new arrivals are checked between archive items.
  func processAnalysis(archiveLimit: Int = 0, profileLimit: Int = 0, mailSummaryLimit: Int = 0) async {
    guard !analyzing else { return }
    analyzing = true
    defer { analyzing = false }
    let installed = await intelligence.modelInstalled()
    await updateSummaryModelAvailability(installed)
    guard installed else {
      state.archiveAnalysisStatus = "Waiting for the local model."
      return
    }
    do {
      var batch: ArraySlice<IndexedMessage>?
      var archived = 0
      var remainingProfiles = profileLimit
      var remainingSummaries = mailSummaryLimit
      var changed = false
      var waitingForSync = false
      var archiveDeferral: String?
      while !Task.isCancelled {
        analysisWakeRequested = false
        guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else {
          state.archiveAnalysisStatus = "Paused while the Mac cools down."
          await setSummaryWorkerPaused(true)
          break
        }
        if let promoted = try await repository.nextPromotedMailSummary(now: Date(), cachedOnly: syncing) {
          let paused = await intelligence.memoryUnderPressure()
          await setSummaryWorkerPaused(paused)
          if analysisWakeRequested { continue }
          if !paused {
            try await processMailSummary(promoted)
            continue
          }
        } else if summaryWorkerPaused {
          await setSummaryWorkerPaused(await intelligence.memoryUnderPressure())
        }
        let row: IndexedMessage
        let reason: AnalysisReason
        if let requested = try await repository.nextRequestedAnalysis() {
          row = requested
          reason = .requested
        } else if let fresh = try await repository.nextAnalysis(historical: false) {
          row = fresh
          reason = .arrival
        } else if remainingSummaries > 0,
          let work = try await repository.nextMailSummary(now: Date(), cachedOnly: syncing, includeHistorical: archiveLimit > 0,
                                                         readerMessageIDs: readerMessagesAwaitingSummary) {
          guard await canPrepareSummary(historical: work.historical) else {
            remainingSummaries = 0
            continue
          }
          if analysisWakeRequested { continue }
          remainingSummaries -= 1
          try await processMailSummary(work)
          continue
        } else if remainingProfiles > 0,
          let work = try await repository.nextProfileSummary(now: Date(), cachedOnly: syncing) {
          guard await canPrepareSummary(historical: work.message.historical) else {
            remainingProfiles = 0
            continue
          }
          if analysisWakeRequested { continue }
          remainingProfiles -= 1
          try await processProfileSummary(work)
          continue
        } else {
          guard archiveLimit > 0 else { break }
          if batch == nil {
            batch = try await accountArchiveCandidates(limit: archiveLimit, cachedOnly: syncing)[...]
            waitingForSync = syncing && batch?.isEmpty == true
          }
          guard let candidate = batch?.popFirst() else {
            if let archiveDeferral {
              state.archiveAnalysisStatus = archiveDeferral
            } else if archived > 0 {
              state.archiveAnalysisStatus = "Checked \(archived) older message(s). Waiting for the next batch."
            } else if waitingForSync {
              state.archiveAnalysisStatus = "Waiting for mailbox sync."
            } else {
              state.archiveAnalysisStatus = "No older mail is ready for analysis."
            }
            break
          }
          if syncing && !candidate.complete {
            waitingForSync = true
            continue
          }
          guard await canAnalyzeArchive() else { break }
          if try await repository.nextRequestedAnalysis() != nil { continue }
          if try await repository.nextAnalysis(historical: false) != nil { continue }
          row = candidate
          reason = .archive
          state.archiveAnalysisStatus = "Checking older mail · \(archived + 1) of up to \(archiveLimit)"
        }
        // A toolbar action can arrive while a database or capacity check is suspended.
        if analysisWakeRequested { continue }
        do {
          switch try await analyzeMessage(row, reason: reason) {
          case .completed:
            diagnose("Triage completed", account: row.location.account.uuidString, item: row.id)
            if reason == .archive { archived += 1 }
          case .unchanged:
            if reason == .archive && archiveDeferral == nil { archiveDeferral = "An older message will be retried later." }
            continue
          case .deferred(let message, let saved):
            diagnose("Triage deferred", account: row.location.account.uuidString, item: row.id)
            if reason == .archive { archiveDeferral = message }
            else { state.status = message }
            if !saved { continue }
          }
          changed = true
          if selectionRequest == row.id { try await openMessage(row.id) }
          if reason != .archive { try await list() }
        } catch is CancellationError {
          break
        } catch {
          diagnose("Triage retry", account: row.location.account.uuidString, item: row.id, error: error)
          // A disconnected account or stale server locator should not starve other accounts.
          guard try await repository.deferAnalysis(row, until: Date().addingTimeInterval(15 * 60), provisional: nil)
          else { continue }
          let message = "Analysis deferred. " + error.localizedDescription
          if reason == .archive { archiveDeferral = message }
          else { state.status = message }
        }
      }
      if changed {
        try await list()
        try await refreshAI()
      }
    } catch {
      diagnose("Analysis queue", error: error)
      state.status = "Analysis paused. " + error.localizedDescription
    }
    // A user can request a message during the last refresh or capacity sample.
    if analysisWakeRequested, !Task.isCancelled,
       ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue {
      Task { await self.processAnalysis() }
    }
  }

  private var readerMessagesAwaitingSummary: [String] {
    guard let selected = state.selected else { return [] }
    let pending = state.conversation.reversed().lazy.filter {
      $0.id != selected.id && $0.logicalSummaryKey != nil && $0.savedMessageSummary == nil
    }
    let anchor = selected.logicalSummaryKey != nil && selected.savedMessageSummary == nil ? [selected.id] : []
    return anchor + pending.prefix(8 - anchor.count).map(\.id)
  }

  private func canPrepareSummary(historical: Bool) async -> Bool {
    let available = historical ? await canAnalyzeArchive() : await !intelligence.memoryUnderPressure()
    await setSummaryWorkerPaused(!available)
    return available
  }

  private func canAnalyzeArchive() async -> Bool {
    if await intelligence.memoryUnderPressure() {
      state.archiveAnalysisStatus = "Paused while memory is under pressure."
      return false
    }
    switch await environment.archiveCapacity() {
    case .available: return !Task.isCancelled
    case .paused(let reason):
      state.archiveAnalysisStatus = reason
      return false
    }
  }

  private func analyzeMessage(_ candidate: IndexedMessage, reason: AnalysisReason) async throws -> AnalysisOutcome {
    let remote = try await hydrate(candidate)
    // Hydration may have persisted a sender warning or restored an owner correction.
    guard let row = try await repository.message(candidate.id), row.location == candidate.location else { return .unchanged }
    let account = row.location.account.uuidString
    if reason == .archive {
      guard !row.archiveExcluded else { return .unchanged }
      if !candidate.complete {
        guard await canAnalyzeArchive(), try await repository.nextRequestedAnalysis() == nil,
              try await repository.nextAnalysis(historical: false) == nil else { return .unchanged }
      }
    }
    let trusted = accounts[account]?.settings.trustedAuthService
    let proof = await Task.detached(priority: .utility) {
      Self.evidence(remote, id: row.id, trustedService: trusted)
    }.value
    let context = accounts[account]?.settings
    let revision = analysisRevision(for: account)
    let prior = assessment(row)
    if reason == .archive, !row.analysisPending, row.analysisRevision == revision {
      guard row.needsTagBackfill else { return .unchanged }
      if let result = prior.result {
        let tags = Self.tagsForAssessment(result, evidence: proof, row: row, correction: prior.correction)
        try await repository.backfillTags(row.id, previousAnalysis: row.analysis, tags: tags)
        return .completed
      }
      // Reconstruct an unreadable assessment instead of selecting the same row on every pass.
    }
    let rule = reason == .archive ? nil : explicitRule(for: row)
    let settings = aiSettings(for: [account])
    let stillCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
      guard let self, self.accounts[account] != nil else { return false }
      return self.analysisRevision(for: account) == revision && self.aiSettings(for: [account]).mode == settings.mode
    }
    let result = await intelligence.triage(
      proof, settings: settings, apiKey: apiKey(for: settings),
      ownerProvidedDestination: rule != nil, priorAssessment: prior.result,
      authorizeCloud: authorization([account], for: settings, validWhen: stillCurrent), summaryBasePrompt: context?.summaryBasePrompt,
      replyBasePrompt: context?.replyBasePrompt, userInitiated: reason == .requested,
      mailboxPatterns: context?[profile: .mailbox])
    try Task.checkCancellation()
    guard stillCurrent() else { return .unchanged }
    // Keep an inconclusive first check of an alert candidate in the fresh work queue.
    // An archive pass must never become the source of a notification.
    var pendingFreshAlert = false
    if reason == .arrival && result.source == .review && (alertMode() == .important || row.isAnnoyanceHeld) {
      pendingFreshAlert = try await repository.arrivalAlertVerdict(row.id) == .awaitingAssessment
    }
    if result.retryWhenAvailable == true || (result.source == .review && (reason == .archive || prior.result != nil || pendingFreshAlert)) {
      let delay = result.retryAfterSeconds ?? (result.retryWhenAvailable == true ? 60 : 3600)
      let until = Date().addingTimeInterval(TimeInterval(delay))
      let providerDeferred = settings.mode == .codex && result.retryAfterSeconds != nil
      let message = providerDeferred ? (result.reviewReasons.last ?? result.explanation) : result.explanation
      let initial = providerDeferred ? try provisionalReview(row, result: result) : nil
      guard try await repository.deferAnalysis(row, until: until, provisional: initial) else { return .unchanged }
      return .deferred(message: "Analysis deferred. " + message, savedProvisional: initial != nil)
    }
    guard let current = try await repository.message(row.id), current.location == row.location else { return .unchanged }
    guard stillCurrent() else { return .unchanged }
    var stored = assessment(current)
    stored.result = result
    if reason != .archive { stored.ownerRule = rule }
    let band = stored.band(complete: current.complete && remote.bodyIssue == nil)
    let ambiguous = result.source == .review || (!result.reviewReasons.isEmpty && band != .safe)
    let suspicious = [.suspicious, .spam, .scam].contains(result.risk)
    let important = result.actionNeeded || result.importance == .high
    // Future foreground filing still needs the original first-arrival assessment.
    // Only an ordinary, non-actionable, unlisted message could ever be auto-filed.
    if isAlertWorker && !important && !current.isAnnoyanceListed {
      try await repository.removeArrivalAlert(row.id)
      return .unchanged
    }
    let attention = stored.correction?.attention ?? (important || (ambiguous && row.location.folder.lowercased() == "inbox"))
    let review = stored.correction?.review ?? (ambiguous || suspicious)
    let tags = Self.tagsForAssessment(result, evidence: proof, row: current, correction: stored.correction)
    let bytes = try JSONEncoder().encode(stored)
    if reason == .archive {
      return try await repository.finishArchiveAnalysis(row, result: bytes, attention: attention,
        review: review, riskBand: band, smartTags: tags, revision: revision) ? .completed : .unchanged
    }
    let firstCompletion = prior.result == nil || (row.analysisRevision == nil && prior.result?.retryWhenAvailable == true)
    let fresh = reason == .arrival && !row.historical && !row.analysisRequested && stored.correction == nil
    let committed = try await repository.finishAnalysis(row, result: bytes, attention: attention,
      review: review, riskBand: band, smartTags: tags, revision: result.source == .review ? nil : revision,
      archive: false, arrivalImportant: fresh ? (important && !ambiguous) : nil)
    guard committed else { return .unchanged }
    if result.source == .review {
      try await repository.deferArchive(row.id, until: Date().addingTimeInterval(TimeInterval(result.retryAfterSeconds ?? 3600)))
    }
    if fresh { await deliverPendingAlert(row.id) }
    guard fresh, firstCompletion, !isAlertWorker else { return .completed }
    if let rule = automaticRule(for: current, assessment: stored), rule.destination != current.location.folder,
       let key = await contentKey(remote),
       try await repository.value(Bool.self, bucket: "filed-" + account, key: key) == nil {
      do { try await move(row.id, to: rule.destination, automatic: true) } catch {
        diagnose("Automatic filing", account: account, item: row.id, error: error)
        try await log("Filing needs review", error.localizedDescription, message: row.id)
      }
    }
    return .completed
  }

  func assessWorkerAlerts() async throws {
    guard await intelligence.modelInstalled(), !Task.isCancelled,
          ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
    for mailbox in accounts.values.sorted(by: { $0.id < $1.id }) {
      guard let mode = alertMode() else { return }
      if mailbox.settings.appleMailAccountID != nil && !mayCheckAppleMail() { continue }
      guard let account = UUID(uuidString: mailbox.id) else { continue }
      for row in try await repository.nextArrivalAlertAssessments(account: account, heldOnly: mode == .all, limit: 6) {
        try await assessWorkerAlert(row)
      }
    }
  }

  func assessWorkerAlert(_ row: IndexedMessage) async throws {
    try Task.checkCancellation()
    guard let mode = alertMode(), mode == .important || row.isAnnoyanceHeld else { return }
    if accounts[row.location.account.uuidString]?.settings.appleMailAccountID != nil && !mayCheckAppleMail() { return }
    do { _ = try await analyzeMessage(row, reason: .arrival) }
    catch is CancellationError { throw CancellationError() }
    catch {
      diagnose("Notification assessment", account: row.location.account.uuidString, item: row.id, error: error)
      try await repository.deferArchive(row.id, until: Date().addingTimeInterval(300))
    }
  }

  /// Keep an initial review visible while Codex retries. Completed and unreadable legacy
  /// assessments retain their exact bytes until a successful replacement is available.
  func provisionalReview(_ row: IndexedMessage, result: TriageResult) throws
    -> (result: Data, attention: Bool, review: Bool, riskBand: RiskBand?)? {
    guard row.complete, row.analysisRevision == nil, result.retryWhenAvailable == true else { return nil }
    var stored = StoredAssessment()
    if let previous = row.analysis {
      guard let decoded = try? JSONDecoder().decode(StoredAssessment.self, from: previous), decoded.result == nil else { return nil }
      stored = decoded
    }
    stored.result = result
    let attention = result.actionNeeded || result.importance == .high || row.location.folder.caseInsensitiveCompare("INBOX") == .orderedSame
    return (try JSONEncoder().encode(stored), stored.correction?.attention ?? attention,
            stored.correction?.review ?? true, stored.band(complete: false))
  }

  /// Reuse completed assessments and cached MIME data when only the local tag rules have changed.
  func backfillCachedTags() async throws {
    while true {
      try Task.checkCancellation()
      let batch = try await repository.cachedTagBackfillBatch(limit: 32)
      guard !batch.isEmpty else { return }
      var changed = Set<String>()
      for row in batch {
        try Task.checkCancellation()
        let bytes = try await repository.body(row.id)
        let stored = assessment(row)
        let trusted = accounts[row.location.account.uuidString]?.settings.trustedAuthService
        let tags = await Task.detached(priority: .utility) { () -> [MailSmartTag]? in
          guard let result = stored.result, let bytes,
            let message = try? PropertyListDecoder().decode(RemoteMessage.self, from: bytes)
          else { return nil }
          let evidence = Self.evidence(message, id: row.id, trustedService: trusted)
          return Self.tagsForAssessment(result, evidence: evidence, row: row, correction: stored.correction)
        }.value
        try Task.checkCancellation()
        if try await repository.finishCachedTagBackfill(row, tags: tags), let tags, tags != row.storedSmartTags {
          changed.insert(row.id)
        }
      }
      if !changed.isEmpty {
        try await list()
        if let id = state.selected?.id, changed.contains(id),
           let row = try await repository.message(id), state.selected?.id == id, selectionRequest == id {
          state.selected?.smartTags = item(row).smartTags
        }
      }
      await Task.yield()
    }
  }

  private nonisolated static func tagsForAssessment(_ result: TriageResult, evidence: MessageEvidence,
                                                    row: IndexedMessage, correction: Correction?) -> [MailSmartTag] {
    guard row.complete, !row.archiveExcluded, correction?.review != true else { return [] }
    return SmartTagPolicy.tags(for: result, message: evidence).compactMap(MailSmartTag.init(rawValue:))
      .filter { $0 != .important || correction?.attention != false }
  }
}
