import Foundation
import MailIntelligence
import MailStore
import MailTransportKit

extension StoredAssessment {
  func band(complete: Bool) -> RiskBand? {
    guard let result else { return nil }
    switch result.risk {
    case .scam: return .scam
    case .spam, .suspicious: return .suspicious
    case .unknown: return nil
    case .ordinary:
      guard complete, result.processingComplete == true, result.source != .review,
        result.reviewReasons.isEmpty || result.hasOnlyRoutineFilingHold,
        correction?.review != true, result.retryWhenAvailable != true
      else { return nil }
      return .safe
    }
  }
}

extension MailClient {
  func scheduleRiskScan() {
    guard environment.schedulesBackgroundWork, riskScan == nil else { return }
    riskScan = Task { [weak self] in
      guard let self else { return }
      defer { self.riskScan = nil }
      do {
        try await self.backfillCachedRisk()
        try await self.backfillCachedTags()
      } catch is CancellationError {
        return
      } catch {
        self.diagnose("Cached risk check", error: error)
        self.state.status = "Local mail checks paused. " + error.localizedDescription
      }
    }
  }

  func backfillCachedRisk() async throws {
    while true {
      try Task.checkCancellation()
      let batch = try await repository.riskBackfillBatch(limit: 32)
      guard !batch.isEmpty else { return }
      diagnose("Cached risk check", "messages=\(batch.count)")
      for row in batch {
        try Task.checkCancellation()
        let data = try await repository.body(row.id)
        let message = await Task.detached(priority: .utility) {
          data.flatMap { try? PropertyListDecoder().decode(RemoteMessage.self, from: $0) }
        }.value
        try await updateCachedRisk(row, message: message)
      }
      try await list()
      // Opening the reader also checks its record before displaying an assessment.
      await Task.yield()
    }
  }

  func updateCachedRisk(_ row: IndexedMessage, message: RemoteMessage?) async throws {
    let trusted = accounts[row.location.account.uuidString]?.settings.trustedAuthService
    var stored = assessment(row)
    let prior = stored.result
    let updated = await Task.detached(priority: .utility) { () -> TriageResult? in
      let evidence = message.map { Self.evidence($0, id: row.id, trustedService: trusted) }
        ?? MessageEvidence(id: row.id, sender: row.sender, subject: row.subject,
                           body: row.snippet, incomplete: true)
      if let finding = SenderRiskPolicy.assess(evidence) {
        return SenderRiskPolicy.applying(finding, to: prior)
      }
      guard let prior else { return nil }
      var checked = prior.requiringPaymentReviewIfNeeded(for: evidence)
      if prior.hasOnlyRoutineFilingHold {
        if evidence.hasNegativeSecuritySignal {
          checked.reviewReasons.append(TriageResult.conflictingSecurityReviewReason)
        }
        if evidence.incomplete {
          checked.processingComplete = false
          checked.reviewReasons.append(TriageResult.incompleteReviewReason)
        }
      }
      return checked.reviewReasons == prior.reviewReasons ? nil : checked
    }.value
    var encoded = row.analysis
    if let updated {
      stored.result = updated
      encoded = try JSONEncoder().encode(stored)
    }
    let inbox = row.location.folder.caseInsensitiveCompare("INBOX") == .orderedSame
    let complete = row.complete && !row.analysisPending && message != nil && message?.bodyIssue == nil
    let band = stored.band(complete: complete)
    let resolvedFilingHold = stored.result?.hasOnlyRoutineFilingHold == true && band == .safe
    try await repository.backfillRisk(
      row.id, previousAnalysis: row.analysis, result: encoded,
      attention: stored.correction?.attention ?? (!resolvedFilingHold && (row.attention || (updated != nil && inbox))),
      review: stored.correction?.review ?? (!resolvedFilingHold && (row.review || updated != nil)),
      riskBand: band)
  }
}
