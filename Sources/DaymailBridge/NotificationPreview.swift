import Foundation
import MailStore
import MailTransportKit

extension MailClient {
  private func notificationRow(_ id: String, accountID: String?) async throws -> IndexedMessage {
    try await start()
    guard let row = try await repository.message(id), !row.isAnnoyanceHeld,
          accountID == nil || accountID.flatMap(UUID.init(uuidString:)) == row.location.account,
          accounts[row.location.account.uuidString] != nil else {
      throw StoreError("This message is no longer available.")
    }
    return row
  }

  /// Read one message without selecting a conversation or changing any provider flags.
  public func notificationPreview(_ id: String, accountID: String?) async throws -> MessageItem {
    let row = try await notificationRow(id, accountID: accountID)
    let remote: RemoteMessage
    do {
      remote = try await hydrate(row)
    } catch {
      try Task.checkCancellation()
      let latest = try await notificationRow(id, accountID: accountID)
      guard latest.location == row.location else { throw StoreError("The message moved while opening.") }
      diagnose("Notification preview body", account: accountID, item: id, error: error)
      var header = item(latest)
      header.bodyLoadError = error.localizedDescription
      return header
    }
    try Task.checkCancellation()
    if row.needsRiskBackfill { try await updateCachedRisk(row, message: remote) }
    let images = await Task.detached(priority: .userInitiated) { MessageCodec.inlineImages(in: remote) }.value
    let latest = try await notificationRow(id, accountID: accountID)
    guard latest.location == row.location else { throw StoreError("The message moved while opening.") }
    var message = item(latest)
    message.body = remote.text
    message.htmlBody = remote.htmlBody
    message.inlineImages = images
    message.bodyLoadError = remote.bodyIssue
    return message
  }

  public func notificationLinkNeedsConfirmation(_ id: String, accountID: String) async throws -> Bool {
    let row = try await notificationRow(id, accountID: accountID)
    return item(row).riskBand != .safe
  }

  /// Refresh only the visible verdict. The cached body and its presentation stay in place.
  public func refreshedNotificationPreview(_ preview: MessageItem) async throws -> MessageItem? {
    let header = item(try await notificationRow(preview.id, accountID: preview.accountID))
    guard header.riskBand != preview.riskBand || header.risk != preview.risk ||
            header.requiresReview != preview.requiresReview || header.analysisSource != preview.analysisSource else {
      return nil
    }
    var updated = preview
    updated.riskBand = header.riskBand
    updated.risk = header.risk
    updated.requiresReview = header.requiresReview
    updated.analysisSource = header.analysisSource
    return updated
  }

  /// A notification may reference an older member hidden by grouping or the current filter.
  public func openNotificationMessage(_ id: String) async throws {
    _ = try await notificationRow(id, accountID: nil)
    if scope == .annoyance { try await perform(.list(.all, query: "", more: false)) }
    try Task.checkCancellation()
    try await openMessage(id)
    try Task.checkCancellation()
    guard state.selected?.id == id else { throw StoreError("This message is no longer available.") }
  }
}
