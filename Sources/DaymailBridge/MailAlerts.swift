import Foundation
import MailStore

public enum MailAlertMode: String, Codable, Sendable {
  case all, important
}

public struct MailAlertEvent: Codable, Equatable, Sendable {
  public let id: String
  public let accountID: String
  public let sender: String
  public let subject: String

  public init(id: String, accountID: String, sender: String, subject: String) {
    self.id = id
    self.accountID = accountID
    self.sender = sender
    self.subject = subject
  }
}

extension MailClient {
  public func configureAlerts(mode: @escaping @MainActor () -> MailAlertMode?,
                              deliver: @escaping @MainActor (MailAlertEvent) async throws -> Void) {
    alertMode = mode
    deliverAlert = deliver
  }

  /// Resolve the envelope immediately before scheduling. Only an Inbox header inserted
  /// by a fresh sync can have an entry in the pending table.
  public func eligibleMailAlert(id: String, accountID: String) async throws -> MailAlertEvent? {
    guard let repository, let row = try await currentMessageForNotification(id), row.location.account.uuidString == accountID,
          accounts[accountID] != nil, folderRole(row.location.folder, account: accountID) == "inbox",
          !row.historical, !row.isConversationDraft, !row.isConversationSent,
          assessment(row).correction == nil,
          let verdict = try await repository.arrivalAlertVerdict(id), let mode = alertMode() else { return nil }
    if mode == .important {
      guard verdict == .important, let result = assessment(row).result,
            result.actionNeeded || result.importance == .high, result.source != .review,
            result.reviewReasons.isEmpty || row.riskBand == .safe else { return nil }
    }
    return MailAlertEvent(id: id, accountID: accountID, sender: row.sender, subject: row.subject)
  }

  public func discardPendingMailAlerts() async throws {
    if !started { try await start() }
    try await repository.discardArrivalAlerts()
  }

  func deliverPendingAlert(_ id: String) async {
    guard !alertDeliveryFailed, let deliverAlert, deliveringAlertIDs.insert(id).inserted else { return }
    defer { deliveringAlertIDs.remove(id) }
    do {
      guard let verdict = try await repository.arrivalAlertVerdict(id),
            let row = try await repository.message(id) else { return }
      let account = row.location.account.uuidString
      if let event = try await eligibleMailAlert(id: id, accountID: account) {
        do {
          try await deliverAlert(event)
          diagnose("Notification delivered", account: account, item: id)
          setSyncIssue(nil, account: account, operation: "alerts")
        } catch is CancellationError { return }
        catch {
          alertDeliveryFailed = true
          setSyncIssue("Mail notification delivery needs attention in Settings.", account: account, operation: "alerts", cause: error)
          return
        }
      } else if alertMode() != nil && verdict == .awaitingAssessment && !row.analysisRequested && assessment(row).correction == nil {
        // A held or important-only arrival may become eligible on its first assessment.
        return
      }
      try await repository.removeArrivalAlert(id)
    } catch {
      diagnose("Update notification", item: id, error: error)
      state.status = "The pending notification could not be updated."
    }
  }

  func retryPendingAlerts() async throws {
    guard deliverAlert != nil else { return }
    guard let mode = alertMode() else { try await repository.discardArrivalAlerts(); return }
    guard !alertDeliveryFailed else { return }
    for id in try await repository.arrivalAlertsForDelivery(importantOnly: mode == .important) {
      try Task.checkCancellation()
      await deliverPendingAlert(id)
      if alertDeliveryFailed { break }
    }
  }

  /// The helper starts only after acquiring exclusive ownership of the local store.
  public func startAlertWorker(mayCheckAppleMail: @escaping @MainActor () -> Bool = { true }) async throws {
    guard !started else { return }
    self.mayCheckAppleMail = mayCheckAppleMail
    isAlertWorker = true
    try await start()
    guard environment.schedulesBackgroundWork else { return }
    timer = Task(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        await self.pollAlertInboxes()
        do { try await Task.sleep(for: self.headerBacklogs.isEmpty ? .seconds(60) : .seconds(5)) }
        catch { return }
      }
    }
  }

  func pollAlertInboxes() async {
    alertDeliveryFailed = false
    do {
      if alertMode() != nil { await checkAlertInboxes() }
      try await retryPendingAlerts()
      if alertMode() != nil && alertAssessmentTask == nil {
        // A slow assessment must not delay the next provider check for newly arrived headers.
        alertAssessmentTask = Task(priority: .utility) {
          defer { self.alertAssessmentTask = nil }
          do { try await self.assessWorkerAlerts() }
          catch is CancellationError {} catch {
            self.diagnose("Notification priority", error: error)
            self.state.status = "Daymail could not finish checking an alert’s priority."
          }
        }
      }
    } catch is CancellationError {} catch {
      diagnose("Notification poll", error: error)
      state.status = "Daymail could not finish checking mail notifications."
    }
  }
}
