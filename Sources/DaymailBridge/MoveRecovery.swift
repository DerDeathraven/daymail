import Foundation
import MailStore
import MailTransportKit

/// Persisted before dispatch. The destination watermark excludes copies that were
/// present before this move, even if they have the same Message-ID and bytes.
struct MoveIntent: Codable, Sendable {
  let eventID: String
  let message: String
  let origin: MailLocation
  let folder: String
  let destinationValidity: UInt32
  let previousHighUID: UInt32
  let messageID: String?
  let digest: String?
  let automatic: Bool
  var appleIdentity: AppleMailMessageIdentity?
  var previousAppleMatches: [UInt32]?

  var bucket: String { "pending-move-" + origin.account.uuidString }
}

extension MailClient {
  func pendingMoves(_ account: String) async throws -> [MoveIntent] {
    try await repository.values(MoveIntent.self, bucket: "pending-move-" + account)
  }

  func hasPendingMove(_ account: String, folder: String) async throws -> Bool {
    try await pendingMoves(account).contains { $0.origin.folder == folder || $0.folder == folder }
  }

  func prepareMove(_ record: IndexedMessage, to folder: String, automatic: Bool) async throws
    -> MoveIntent
  {
    let source = record.location
    let account = source.account.uuidString
    guard
      try await repository.value(MoveIntent.self, bucket: "pending-move-" + account, key: record.id)
        == nil
    else {
      throw StoreError("Synchronize the mailbox to verify the previous move.")
    }
    let body = try await hydrate(record)
    let digest = await contentKey(body)
    let service = try transport(account)
    let target: FolderInventory
    let apple = service is any IdentityCheckedMailTransport
    if apple, let messageID = body.messageID, !messageID.isEmpty {
      target = try await service.lookup(folder: folder, messageID: messageID)
    } else {
      target = try await service.inventory(folder: folder)
    }
    guard try await repository.message(record.id)?.location == source else {
      throw StoreError("The message moved before filing could start.")
    }
    var item = AuditItem()
    item.title = automatic ? "Automatic filing started" : "Move started"
    item.detail = "\(source.folder) → \(folder). Awaiting server verification."
    let event = FilingEvent(display: item, message: record.id)
    var intent = MoveIntent(
      eventID: item.id, message: record.id, origin: source, folder: folder,
      destinationValidity: target.uidValidity, previousHighUID: target.uids.max() ?? 0,
      messageID: body.messageID, digest: digest, automatic: automatic)
    if apple {
      intent.appleIdentity = try appleIdentity(record)
      // Unlike IMAP UIDs, Mail's local message numbers need not increase on a move.
      if body.messageID?.isEmpty == false { intent.previousAppleMatches = target.uids }
    }
    var changes = [
      try JournalChange(put: intent, bucket: intent.bucket, key: record.id),
      try JournalChange(put: event, bucket: "activity", key: item.id),
    ]
    if let digest {
      changes.append(try JournalChange(put: true, bucket: "filed-" + account, key: digest))
    }
    try await repository.commit(changes)
    events[item.id] = event
    refreshState()
    return intent
  }

  func finishMove(
    _ intent: MoveIntent, title: String, detail: String, destination: MailLocation? = nil,
    cachedID: String? = nil
  ) async throws {
    var item = AuditItem()
    item.id = intent.eventID
    item.title = title
    item.detail = detail
    item.canUndo = destination != nil
    let event = FilingEvent(
      display: item, message: cachedID ?? intent.message, origin: intent.origin,
      destination: destination)
    try await repository.commit([
      try JournalChange(put: event, bucket: "activity", key: item.id),
      JournalChange(removing: intent.bucket, key: intent.message),
    ])
    setSyncIssue(nil, account: intent.origin.account.uuidString, operation: "move/" + intent.eventID)
    events[item.id] = event
    refreshState()
  }

  func applyVerifiedMove(_ intent: MoveIntent, destination: MailLocation, recovered: Bool)
    async throws
  {
    let current = try await repository.message(intent.message)?.location
    var cached = try await repository.byLocation(destination)
    if let identity = intent.appleIdentity, let previous = cached, try appleIdentity(previous) != identity {
      try await repository.forgetMessage(previous.id, at: destination)
      cached = nil
    }
    let cachedID: String
    if current == destination {
      // The application stopped after relocating the row and before committing the audit item.
      cachedID = intent.message
    } else if current == intent.origin || current == nil {
      if let cached {
        // A concurrent sync may already have discovered the destination with its own local ID.
        cachedID = cached.id
      } else if current == intent.origin {
        try await repository.relocate(intent.message, from: intent.origin, to: destination,
          archiveExcluded: excludesArchive(destination.folder, account: destination.account.uuidString))
        cachedID = intent.message
      } else {
        let service = try transport(destination.account.uuidString)
        let fetched: [RemoteMessage]
        if let checked = service as? any IdentityCheckedMailTransport, let expected = intent.appleIdentity {
          fetched = [try await checked.fetch(folder: destination.folder, uidValidity: destination.validity,
                                             uid: destination.uid, includeBody: true, expecting: expected)]
        } else {
          fetched = try await service.fetch(folder: destination.folder, uidValidity: destination.validity,
                                            uids: [destination.uid], includeBody: true)
        }
        guard fetched.count == 1, let message = fetched.first, message.uid == destination.uid else {
          try await finishMove(
            intent, title: "Move needs review",
            detail: "The destination message disappeared before it could be cached.")
          return
        }
        cachedID = try await cache(
          message, in: destination, body: true, historical: true, id: intent.message)
      }
    } else {
      try await finishMove(
        intent, title: "Move needs review",
        detail: "The locally cached message changed during the move.")
      return
    }
    let title =
      recovered
      ? "Recovered verified move" : (intent.automatic ? "Automatically filed" : "Moved message")
    try await finishMove(
      intent, title: title, detail: "\(intent.origin.folder) → \(destination.folder)",
      destination: destination, cachedID: cachedID)
  }

  /// Recovery only reads the server. An ambiguous command is never dispatched again.
  func recoverMoves(_ account: String, folders: [String]) async throws {
    for intent in try await pendingMoves(account) {
      guard operationIDs.insert(intent.message).inserted else { continue }
      defer { operationIDs.remove(intent.message) }
      guard folders.contains(intent.origin.folder), folders.contains(intent.folder) else {
        try await finishMove(
          intent, title: "Move needs review",
          detail: "A folder used by the interrupted move is no longer available.")
        continue
      }
      do {
        try await verifyMove(intent)
      } catch {
        setSyncIssue("Move verification is pending. " + error.localizedDescription,
                     account: account, operation: "move/" + intent.eventID)
      }
    }
  }

  private func verifyMove(_ intent: MoveIntent) async throws {
    let source = intent.origin
    let server = try transport(source.account.uuidString)
    let original = try await server.inventory(folder: source.folder)
    guard original.uidValidity == source.validity, !original.uids.contains(source.uid) else {
      try await finishMove(
        intent, title: "Move needs review",
        detail: "The original UID still exists or its mailbox generation changed.")
      return
    }
    guard let digest = intent.digest else {
      try await finishMove(
        intent, title: "Move needs review",
        detail: "The original message had no content digest for verification.")
      return
    }
    let matches: FolderInventory
    if let messageID = intent.messageID, !messageID.isEmpty {
      matches = try await server.lookup(folder: intent.folder, messageID: messageID)
    } else {
      matches = try await server.inventory(folder: intent.folder)
    }
    let candidates: Set<UInt32>
    if intent.appleIdentity != nil {
      guard let previous = intent.previousAppleMatches else {
        try await finishMove(intent, title: "Move needs review",
                             detail: "The message lacked an identifier for Apple Mail recovery.")
        return
      }
      candidates = Set(matches.uids).subtracting(previous)
    } else {
      candidates = Set(matches.uids.filter { $0 > intent.previousHighUID })
    }
    guard matches.uidValidity == intent.destinationValidity, (1...16).contains(candidates.count)
    else {
      try await finishMove(
        intent, title: "Move needs review",
        detail:
          "The destination generation changed or its new message candidates could not be verified.")
      return
    }
    var verified: [UInt32] = []
    for uid in candidates {
      let messages = try await server.fetch(
        folder: intent.folder, uidValidity: matches.uidValidity, uids: [uid], includeBody: true)
      guard messages.count == 1, let message = messages.first, message.uid == uid,
        let key = await contentKey(message)
      else {
        try await finishMove(
          intent, title: "Move needs review",
          detail: "A candidate message changed or could not be compared.")
        return
      }
      if key == digest { verified.append(uid) }
    }
    guard verified.count == 1, let uid = verified.first else {
      try await finishMove(
        intent, title: "Move needs review",
        detail: "The destination did not contain exactly one new copy with matching content.")
      return
    }
    let destination = MailLocation(source.account, intent.folder, matches.uidValidity, uid)
    try await applyVerifiedMove(intent, destination: destination, recovered: true)
  }
}
