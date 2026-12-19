import Foundation
import MailStore
import MailTransportKit
import UniformTypeIdentifiers

struct FlagIntent: Codable, Sendable, Equatable {
  let id: String
  let location: MailLocation
  var read: Bool?
  var flag: Bool?
}

extension MailClient {
  /// The full reader calls this once the selected body is on screen. Previews,
  /// background downloads and other cards in a conversation never call it.
  public func markDisplayedMessageRead(_ id: String) async {
    guard let selected = state.selected, selected.id == id, !selected.isRead,
          selected.bodyLoadError == nil, !selected.isServerDraft, !isAlertWorker else { return }
    do {
      let row = try await required(id)
      guard !Task.isCancelled, selectionRequest == id, state.selected?.id == id,
            row.location.account.uuidString == selected.accountID, row.location.folder == selected.folder,
            row.isAnnoyanceHeld == selected.isAnnoyanceHeld, row.complete, !row.isConversationDraft,
            !row.read, flagIntents[id]?.read == nil else { return }
      // Once displayed, the write must survive the reader disappearing.
      try await Task { try await self.changeFlags(row, read: true, flag: nil) }.value
    } catch {
      // Reading cached mail must still work offline. Sync retries the journaled change.
      setSyncIssue(error.localizedDescription, account: selected.accountID, operation: "flags/" + id, cause: error)
    }
  }

  func flags(_ id: String, read: Bool?, flag: Bool?) async throws {
    try await changeFlags(required(id), read: read, flag: flag)
  }

  private func changeFlags(_ r: IndexedMessage, read: Bool?, flag: Bool?) async throws {
    let id = r.id
    let old = flagIntents[id]
    let intent = FlagIntent(
      id: id, location: r.location, read: read ?? old?.read, flag: flag ?? old?.flag)
    try await repository.put(intent, bucket: "flags", key: id)
    flagIntents[id] = intent
    if let read {
      // Persist the intent before publishing the local change, even offline.
      try await repository.updateFlags(id, read: read, flagged: nil)
      // The unread list may remove this row before it refreshes the conversation.
      if state.selected?.id == id { state.selected?.isRead = read }
      try await list()
    }
    try await applyFlags(intent)
    setSyncIssue(nil, account: r.location.account.uuidString, operation: "flags/" + id)
    if flag != nil { try await list() }
  }

  func applyFlags(_ intent: FlagIntent) async throws {
    // A manual reversal can arrive before the automatic read reaches the server.
    // Keep provider writes in order and skip superseded retries.
    while let prior = flagWrites[intent.id] { _ = try? await prior.value }
    guard flagIntents[intent.id] == intent else { return }
    let write = Task {
      defer { flagWrites[intent.id] = nil }
      try await sendFlags(intent)
    }
    flagWrites[intent.id] = write
    try await write.value
  }

  private func sendFlags(_ intent: FlagIntent) async throws {
    let l = intent.location
    guard let record = try await repository.message(intent.id), record.location == l else {
      try await repository.remove(bucket: "flags", key: intent.id)
      flagIntents[intent.id] = nil
      throw StoreError("A flag change was cancelled because the message moved.")
    }
    let service = try transport(l.account.uuidString)
    if let checked = service as? any IdentityCheckedMailTransport {
      try await checked.setFlags(folder: l.folder, uidValidity: l.validity, uid: l.uid,
                                 isRead: intent.read, isFlagged: intent.flag, expecting: appleIdentity(record))
    } else {
      try await service.setFlags(folder: l.folder, uidValidity: l.validity, uid: l.uid,
                                 isRead: intent.read, isFlagged: intent.flag)
    }
    flagChangesDuringRefresh?.insert(intent.id)
    guard flagIntents[intent.id] == intent else { return }
    try await repository.updateFlags(intent.id, read: intent.read, flagged: intent.flag)
    guard flagIntents[intent.id] == intent else { return }
    try await repository.remove(bucket: "flags", key: intent.id)
    if flagIntents[intent.id] == intent { flagIntents[intent.id] = nil }
  }
  func move(_ id: String, to folder: String, automatic: Bool) async throws {
    guard operationIDs.insert(id).inserted else {
      throw StoreError("This message is already being moved.")
    }
    defer { operationIDs.remove(id) }
    let r = try await required(id)
    let l = r.location
    let account = l.account.uuidString
    guard accounts[account]?.folders.contains(folder) == true else {
      throw StoreError("Choose a folder in the same account.")
    }
    guard folder != l.folder else { return }
    guard !automatic || (!r.historical && !unsafeDestination(folder, account: account)) else {
      return
    }
    let intent = try await prepareMove(r, to: folder, automatic: automatic)
    if automatic {
      let latest = try await required(id)
      guard latest.location == l,
        automaticRule(for: latest, assessment: assessment(latest))?.destination == folder else {
        try await finishMove(intent, title: "Automatic filing cancelled",
          detail: "The message or the filing rule changed.")
        return
      }
    }
    let service = try transport(account)
    let target: RemoteLocation?
    if let checked = service as? any IdentityCheckedMailTransport {
      target = try await checked.move(folder: l.folder, uidValidity: l.validity, uid: l.uid,
                                      to: folder, expecting: appleIdentity(r))
    } else {
      target = try await service.move(folder: l.folder, uidValidity: l.validity, uid: l.uid, to: folder)
    }
    if let target {
      // COPYUID binds the command itself to the resulting UID and generation.
      let new = MailLocation(l.account, target.folder, target.uidValidity, target.uid)
      try await applyVerifiedMove(intent, destination: new, recovered: false)
    } else {
      // The durable intent remains until a read-only comparison can verify it.
      state.selected = nil
      selectionRequest = nil
    }
    try await refreshVisible(id)
  }
  func undo(_ eventID: String) async throws {
    guard var e = events[eventID], e.display.canUndo, let origin = e.origin,
      let destination = e.destination,
      let id = e.message, try await repository.message(id)?.location == destination
    else {
      throw StoreError("The message has changed location since this move.")
    }
    try await move(id, to: origin.folder, automatic: false)
    e.display.canUndo = false
    try await repository.put(e, bucket: "activity", key: eventID)
    recordActivity(e)
  }

  private func addresses(_ input: String) -> [String] {
    input.split(whereSeparator: { $0 == "," || $0 == ";" }).map { Self.address(String($0)) }.filter
    { !$0.isEmpty }
  }
  func outgoing(_ d: ComposeDraft) async throws -> OutgoingMessage {
    guard let a = accounts[d.accountID], let id = UUID(uuidString: d.id) else {
      throw StoreError("Choose the sending account.")
    }
    let attachments = try await Task.detached {
      try d.attachments.map { url in
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 32 * 1024 * 1024 else { throw StoreError("An attachment exceeds 32 MiB.") }
        return MailFile(
          name: url.lastPathComponent,
          mimeType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream", data: try Data(contentsOf: url))
      }
    }.value
    var header: MailHeader?
    var replyTarget: AppleMailReplyTarget?
    if let id = d.inReplyToID, let r = try await repository.message(id),
      r.location.account.uuidString == d.accountID {
      header = try JSONDecoder().decode(MailHeader.self, from: r.header)
      if let provider = a.settings.appleMailAccountID, header?.messageID != nil {
        replyTarget = AppleMailReplyTarget(
          accountID: provider,
          location: RemoteLocation(folder: r.location.folder, uidValidity: r.location.validity, uid: r.location.uid),
          identity: try appleIdentity(r))
      }
    }
    var message = OutgoingMessage(
      id: id, from: a.settings.address, to: addresses(d.to), cc: addresses(d.cc),
      bcc: addresses(d.bcc), subject: d.subject, text: d.outgoingText,
      attachments: attachments, inReplyTo: header?.messageID,
      references: (header?.references ?? []) + [header?.messageID].compactMap { $0 })
    message.appleMailReplyTarget = replyTarget
    return message
  }
  func editServerDraft(_ id: String) async throws {
    if var local = state.drafts.first(where: { $0.id == id }) {
      if local.originalMessage == nil, let parentID = local.inReplyToID,
        let account = accounts[local.accountID],
        let parent = try? await repository.message(parentID),
        parent.location.account.uuidString == local.accountID,
        let bytes = try? await repository.body(parentID),
        let remote = try? await Task.detached(operation: {
          try PropertyListDecoder().decode(RemoteMessage.self, from: bytes)
        }).value
      {
        let original = OriginalMessage(sender: parent.sender,
          date: Date(timeIntervalSince1970: Double(parent.timestamp)), body: remote.text)
        local.recoverLegacyReply(original: original, accountSignature: account.settings.signature)
      }
      state.editingDraft = local
      return
    }
    let r = try await required(id)
    let m = try await hydrate(r)
    guard accounts[r.location.account.uuidString]?.settings.appleMailAccountID == nil, m.isDraft == true,
      folderRole(r.location.folder, account: r.location.account.uuidString) == "drafts"
    else {
      throw StoreError("Only a server draft can be edited in place.")
    }
    try await openMessage(id)
    guard let item = state.selected, item.id == id else { return }
    var draft = ComposeDraft()
    draft.id = id
    draft.accountID = r.location.account.uuidString
    draft.to = m.to.joined(separator: ", ")
    draft.cc = m.cc.joined(separator: ", ")
    draft.bcc = m.bcc?.joined(separator: ", ") ?? ""
    draft.subject = m.subject
    draft.body = m.text
    draft.attachments = item.attachments.compactMap(\.localURL)
    let copy = DraftCopy(draft: draft, location: r.location)
    try await repository.commit([
      JournalChange(put: draft, bucket: "draft", key: id),
      JournalChange(put: copy, bucket: "draftcopy", key: id),
    ])
    draftCopies[id] = copy
    state.drafts.append(draft)
    state.editingDraft = draft
  }
  func saveDraft(_ d: ComposeDraft) async throws {
    guard accounts[d.accountID] != nil, UUID(uuidString: d.id) != nil else {
      throw StoreError("Choose a sending account.")
    }
    guard entries[d.id] == nil else { return }
    let token = UUID()
    saveTokens[d.id] = token
    let staged = try await snapshot(d)
    guard saveTokens[d.id] == token, entries[d.id] == nil else { return }
    try await repository.put(staged, bucket: "draft", key: d.id)
    guard saveTokens[d.id] == token else { return }
    state.drafts.removeAll { $0.id == d.id }
    state.drafts.append(staged)
    diagnose("Draft saved", account: d.accountID, item: d.id)
  }
  func discardDraft(_ id: String) async throws {
    saveTokens[id] = nil
    try await repository.remove(bucket: "draft", key: id)
    state.drafts.removeAll { $0.id == id }
    if let old = draftCopies[id] { try await cleanCopy(old) }
  }
  func cleanCopy(_ copy: DraftCopy) async throws {
    let l = copy.location
    let server = try transport(l.account.uuidString)
    let inv = try await server.inventory(folder: l.folder)
    if inv.uidValidity == l.validity, inv.uids.contains(l.uid) {
      try await server.removeDraft(folder: l.folder, uidValidity: l.validity, uid: l.uid)
    }
    try await repository.remove(bucket: "draftcopy", key: copy.draft.id)
    draftCopies[copy.draft.id] = nil
  }
  func roleFolder(_ role: String, account: String) -> String? {
    guard let mailbox = accounts[account] else { return nil }
    let override = role == "sent" ? mailbox.settings.sentFolder : mailbox.settings.draftsFolder
    if let override { return mailbox.folders.contains(override) ? override : nil }
    return mailbox.folders.first { folderRole($0, account: account) == role }
  }
  func flushDrafts() async {
    var recoveringIDs = Set<String>()
    var issues = [String: String]()
    do {
      for pending in try await repository.values(DraftAppend.self,bucket:"draft-append") {
        guard accounts[pending.draft.accountID] != nil else { continue }
        recoveringIDs.insert(pending.draft.id)
        do { try await synchronizeDraft(pending,recovering:true) }
        catch {
          diagnose("Draft recovery", account: pending.draft.accountID, item: pending.draft.id, error: error)
          issues[pending.draft.accountID] = "Draft recovery: " + error.localizedDescription
        }
      }
    } catch {
      diagnose("Draft recovery", error: error)
      state.status = error.localizedDescription
      return
    }
    for old in Array(draftCopies.values)
    where !state.drafts.contains(where: { $0.id == old.draft.id }) {
      do { try await cleanCopy(old) } catch {
        diagnose("Draft cleanup", account: old.draft.accountID, item: old.draft.id, error: error)
        issues[old.draft.accountID] = error.localizedDescription
      }
    }
    for draft in state.drafts where draftCopies[draft.id]?.draft != draft && !recoveringIDs.contains(draft.id) {
      guard accounts[draft.accountID]?.settings.appleMailAccountID == nil,
        let folder = roleFolder("drafts",account:draft.accountID) else { continue }
      do {
        try await synchronizeDraft(DraftAppend(draft:draft,folder:folder,revision:UUID()),recovering:false)
      } catch {
        diagnose("Draft upload", account: draft.accountID, item: draft.id, error: error)
        issues[draft.accountID] = "Draft sync: " + error.localizedDescription
      }
    }
    for account in accounts.keys { setSyncIssue(issues[account], account: account, operation: "drafts") }
  }
  func enqueue(_ editorDraft: ComposeDraft, unsubscribe job: UnsubscribeJob? = nil) async throws {
    let draft = try await snapshot(editorDraft)
    saveTokens[draft.id] = nil
    guard operationIDs.insert(draft.id).inserted else { return }
    defer { operationIDs.remove(draft.id) }
    guard entries[draft.id] == nil else { throw StoreError("This send has already been queued.") }
    let m = try await outgoing(draft)
    if let job, job.recipient.caseInsensitiveCompare(m.from) != .orderedSame {
      throw StoreError("The account’s sending address changed while preparing the unsubscribe request.")
    }
    let all = m.to + m.bcc + m.cc
    guard !all.isEmpty, all.allSatisfy({ $0.contains("@") && !$0.contains(where: \.isNewline) })
    else { throw StoreError("Enter a valid recipient before sending.") }
    // Snapshot bytes so retrying the outbox cannot pick up a modified file.
    var entry = OutboxEntry(draft: draft, phase: .queued, note: "Waiting to send")
    if accounts[draft.accountID]?.settings.appleMailAccountID == nil, let parent = m.inReplyTo {
      entry.smtpMessageID = m.messageID
      entry.replyParentMessageID = parent
    }
    var changes = try [
      JournalChange(put: m, bucket: "submission", key: draft.id),
      JournalChange(put: entry, bucket: "outbox", key: draft.id),
      JournalChange(removing: "draft", key: draft.id),
    ]
    if let job { changes.append(try JournalChange(put: job, bucket: "unsubscribe", key: job.id)) }
    try await repository.commit(changes)
    if let job { unsubscribeJobs[job.id] = job }
    recordOutboxPhase(entry)
    entries[draft.id] = entry
    refreshState()
    state.drafts.removeAll { $0.id == draft.id }
    Task { await self.drainOutbox() }
  }
  private func persist(_ e: OutboxEntry) async throws {
    try await repository.put(e, bucket: "outbox", key: e.draft.id)
    if entries[e.draft.id]?.phase != e.phase { recordOutboxPhase(e) }
    entries[e.draft.id] = e
    refreshState()
  }
  private func recordOutboxPhase(_ entry: OutboxEntry) {
    let provider = accounts[entry.draft.accountID]?.settings.appleMailAccountID == nil ? "SMTP" : "Apple Mail"
    diagnose(entry.draft.inReplyToID == nil ? "Outgoing message" : "Outgoing reply",
             "\(provider) · \(entry.phase.rawValue)", account: entry.draft.accountID, item: entry.draft.id,
             failed: entry.phase == .rejected || entry.phase == .uncertain)
  }

  func drainOutbox() async {
    guard !draining else { return }
    draining = true
    defer { draining = false }
    for var e in Array(entries.values) where e.phase != .done && e.phase != .rejected {
      do {
        guard
          let m = try await repository.value(
            OutgoingMessage.self, bucket: "submission", key: e.draft.id)
        else { continue }
        let server = try transport(e.draft.accountID)
        let usesAppleMail = accounts[e.draft.accountID]?.settings.appleMailAccountID != nil
        if e.phase == .queued {
          e.phase = .submitting
          e.note = usesAppleMail ? "Submitting to Apple Mail" : "Submitting to the mail server"
          try await persist(e)
          do { _ = try await server.send(m) } catch {
            diagnose("Submit message", account: e.draft.accountID, item: e.draft.id, error: error)
            let outcome = error as? MailSubmissionError
            if outcome == .temporary {
              e.phase = .queued
            } else if outcome == .rejected || error is MailTransportError
              || error as? AppleMailAutomationError == .permissionDenied
              || error as? AppleMailAutomationError == .accountUnavailable {
              e.phase = .rejected
            } else {
              e.phase = .uncertain
            }
            e.note = error.localizedDescription
            try await persist(e)
            if e.phase == .rejected { try await continueRejectedUnsubscribe(e) }
            continue
          }
          e.phase = .accepted
          e.note = usesAppleMail ? "Apple Mail accepted the message." : "Delivered to SMTP. Saving Sent copy."
          try await persist(e)
        }
        if usesAppleMail {
          if e.phase == .accepted {
            e.phase = .done
            e.note = "Submitted to Apple Mail"
            var activity = AuditItem()
            activity.title = e.note
            activity.detail = unsubscribeJobs[e.draft.id] == nil ? e.draft.subject : "Newsletter unsubscribe request"
            let event = FilingEvent(display: activity, message: nil)
            try await repository.commit([
              JournalChange(put: e, bucket: "outbox", key: e.draft.id),
              JournalChange(removing: "submission", key: e.draft.id),
              JournalChange(put: event, bucket: "activity", key: activity.id)
            ])
            recordOutboxPhase(e)
            entries[e.draft.id] = e
            recordActivity(event)
            refreshState()
            scheduleSentRefresh(account: e.draft.accountID)
          } else if e.phase == .submitting || e.phase == .uncertain {
            e.phase = .uncertain
            e.note = "Check Outbox and Sent in Apple Mail before retrying. Delivery could not be verified."
            try await persist(e)
          }
          continue
        }
        guard let sent = roleFolder("sent", account: e.draft.accountID) else {
          throw StoreError("Check delivery in webmail. The account has no identified Sent folder.")
        }
        let copies = try await server.lookup(folder: sent, messageID: m.messageID)
        if copies.uids.isEmpty {
          guard e.phase == .accepted else {
            e.note = "Delivery needs review. Check Sent and the recipient before retrying."
            try await persist(e)
            continue
          }
          e.phase = .savingCopy
          try await persist(e)
          _ = try await server.append(m, to: sent, isDraft: false)
        }
        e.phase = .done
        e.note = "Sent"
        try await persist(e)
        scheduleSentRefresh(account: e.draft.accountID)
        try await repository.remove(bucket: "submission", key: e.draft.id)
        try await log("Sent message", unsubscribeJobs[e.draft.id] == nil ? e.draft.subject : "Newsletter unsubscribe request")
      } catch {
        diagnose("Outbox", e.phase.rawValue, account: e.draft.accountID, item: e.draft.id, error: error)
        e.note = error.localizedDescription
        do { try await persist(e) }
        catch { diagnose("Outbox checkpoint", account: e.draft.accountID, item: e.draft.id, error: error) }
      }
    }
  }
  func returnToDraft(_ id: String) async throws {
    guard !draining, let e = entries[id],
      [.queued, .rejected, .uncertain, .submitting].contains(e.phase)
    else {
      throw StoreError("This message was accepted or is being submitted. Check Sent.")
    }
    var copy = e.draft
    copy.id = UUID().uuidString
    var changes = try [
      JournalChange(put: copy, bucket: "draft", key: copy.id),
      JournalChange(removing: "outbox", key: id), JournalChange(removing: "submission", key: id),
    ]
    var job = unsubscribeJobs[id]
    if var updated = job {
      if updated.phase == .queued {
        updated.awaitingPublisher = [.submitting, .uncertain].contains(e.phase)
        updated.phase = .needsUser
        updated.detail = "The unsubscribe email was returned to Drafts for manual review."
      }
      job = updated
      changes.append(try JournalChange(put: updated, bucket: "unsubscribe", key: id))
    }
    try await repository.commit(changes)
    if let job { unsubscribeJobs[id] = job }
    state.drafts.append(copy)
    entries[id] = nil
    refreshState()
  }
}
