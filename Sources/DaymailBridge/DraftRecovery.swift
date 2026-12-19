import Foundation
import MailStore
import MailTransportKit

/// One stable SMTP-style ID per IMAP APPEND attempt. The draft's public ID stays
/// stable across revisions, but the revision ID makes an interrupted save discoverable.
struct DraftAppend: Codable, Sendable {
  let draft: ComposeDraft
  let folder: String
  let revision: UUID
}

extension MailClient {
  func synchronizeDraft(_ attempt: DraftAppend, recovering: Bool) async throws {
    let draft = attempt.draft
    guard let account = UUID(uuidString: draft.accountID) else {
      throw StoreError("Invalid draft account.")
    }
    let server = try transport(draft.accountID)
    var value = try await outgoing(draft)
    value.id = attempt.revision
    var location: MailLocation?
    if recovering {
      let hits = try await server.lookup(folder: attempt.folder, messageID: value.messageID)
      if hits.uids.count > 1 {
        throw StoreError(
          "Multiple server copies match this draft revision. Review the Drafts folder.")
      }
      if let uid = hits.uids.first {
        let match = try await server.fetch(
          folder: attempt.folder, uidValidity: hits.uidValidity, uids: [uid], includeBody: true
        ).first
        guard match?.isDraft == true && match?.subject == draft.subject else {
          throw StoreError("The recovered server copy has changed. Check the Drafts folder.")
        }
        location = MailLocation(account, attempt.folder, hits.uidValidity, uid)
      }
    }
    if location == nil {
      if !state.drafts.contains(where: { $0.id == draft.id }) {
        try await repository.remove(bucket: "draft-append", key: draft.id)
        return
      }
      // Verify connectivity and mailbox identity before reserving a new attempt.
      _ = try await server.inventory(folder: attempt.folder)
      try await repository.put(attempt, bucket: "draft-append", key: draft.id)
      guard let remote = try await server.append(value, to: attempt.folder, isDraft: true) else {
        throw StoreError("Waiting to identify the saved draft on the server.")
      }
      location = MailLocation(account, remote.folder, remote.uidValidity, remote.uid)
    }
    guard let location else { return }
    if let old = draftCopies[draft.id], old.location != location { try await cleanCopy(old) }
    let copy = DraftCopy(draft: draft, location: location)
    try await repository.commit([
      JournalChange(put: copy, bucket: "draftcopy", key: draft.id),
      JournalChange(removing: "draft-append", key: draft.id),
    ])
    draftCopies[draft.id] = copy
    diagnose("Server draft saved", recovering ? "Recovery" : "Upload", account: draft.accountID, item: draft.id)
  }
}
