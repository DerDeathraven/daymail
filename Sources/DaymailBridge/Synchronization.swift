import Foundation
import MailStore
import MailTransportKit

extension MailClient {
  private static let normalSyncInterval: Duration = .seconds(90)

  func transport(_ id: String) throws -> any MailTransport {
    if let service = transports[id] { return service }
    guard let a = accounts[id]?.settings, let uuid = UUID(uuidString: id) else {
      throw StoreError("Choose a connected account.")
    }
    if let mailID = a.appleMailAccountID {
      let service = environment.makeAppleMailTransport(mailID, a.address)
      transports[id] = service
      return service
    }
    let service = try environment.makeTransport(
      TransportAccount(
        id: uuid, address: a.address, username: a.username,
        imap: MailEndpoint(host: a.imapHost, port: a.imapPort, startTLS: a.imapPort == 143),
        smtp: MailEndpoint(
          host: a.smtpHost, port: a.smtpPort, startTLS: [587, 25].contains(a.smtpPort))))
    transports[id] = service
    return service
  }
  func saveAccount(_ a: AccountSettings, password: String) async throws {
    guard accounts[a.id]?.settings.appleMailAccountID == a.appleMailAccountID else {
      throw StoreError("Connect a different mailbox as a new account.")
    }
    if a.appleMailAccountID != nil {
      guard let old = accounts[a.id]?.settings, old.address == a.address, !a.name.isEmpty else {
        throw StoreError("The linked address must match the one selected in Apple Mail.")
      }
      try await storeAccount(a)
      return
    }
    guard let id = UUID(uuidString: a.id), id != Self.apiKeyID, !a.name.isEmpty,
      a.address.contains("@"),
      !a.username.isEmpty, !a.imapHost.isEmpty, !a.smtpHost.isEmpty,
      (1...65535).contains(a.imapPort), (1...65535).contains(a.smtpPort)
    else { throw StoreError("Complete the account and server details.") }
    if let sent = a.sentFolder, sent == a.draftsFolder {
      throw StoreError("Choose different folders for Sent and Drafts.")
    }
    if [a.sentFolder,a.draftsFolder].compactMap({ $0 }).contains(where:{ $0.caseInsensitiveCompare("INBOX") == .orderedSame }) {
      throw StoreError("Choose a dedicated folder for sent mail and drafts.")
    }
    if let old = accounts[a.id]?.settings, old.imapHost != a.imapHost || old.username != a.username
    {
      throw StoreError(
        "Add the changed mailbox as a new account so its messages have a separate cache.")
    }
    if !password.isEmpty {
      try environment.setPassword(password, id)
    } else {
      _ = try environment.getPassword(id)
    }
    try await storeAccount(a)
  }
  func disconnect(_ id: String) async throws {
    guard let account = accounts[id], let uuid = UUID(uuidString: id), uuid != Self.apiKeyID else {
      throw StoreError("Invalid account.")
    }
    guard !syncing, !draining, !analyzing, operationIDs.isEmpty,
          !unsubscribeTasks.keys.contains(where: { unsubscribeJobs[$0]?.accountID == id }) else {
      throw StoreError("An account operation is in progress. Try again when it finishes.")
    }
    guard !entries.values.contains(where: { $0.draft.accountID == id && $0.phase != .done }) else {
      throw StoreError("Resolve the account’s outbox before removing it.")
    }
    if dotGrants[id] != nil { try await revokeDotAccess(accountID: id) }
    for draft in dotAccess.saved where draft.accountID == id { try await discardLocalDotDraft(draft.id) }
    for intent in try await pendingMoves(id) {
      try await repository.remove(bucket: intent.bucket, key: intent.message)
    }
    try await repository.remove(bucket: "inbox-check", key: id)
    let forgottenJobs = unsubscribeJobs.values.filter { $0.accountID == id }
    let receipts = try await repository.values(MailLocation.self, bucket: "unsubscribe-receipt").filter { $0.account == uuid }
    try await repository.commit([JournalChange(removing: "account", key: id)] + forgottenJobs.map {
      JournalChange(removing: "unsubscribe", key: $0.id)
    } + receipts.map { JournalChange(removing: "unsubscribe-receipt", key: receiptKey($0)) })
    for job in forgottenJobs { unsubscribeJobs[job.id] = nil }
    state.accountSync[id] = nil
    idleTasks.removeValue(forKey: id)?.cancel()
    let prefix = id + "/"
    headerBacklogs = headerBacklogs.filter { !$0.hasPrefix(prefix) }
    flagCursor = flagCursor.filter { !$0.key.hasPrefix(prefix) }
    lastSecondaryFolderCheck = lastSecondaryFolderCheck.filter { !$0.key.hasPrefix(prefix) }
    syncIssues = syncIssues.filter { !$0.key.hasPrefix(prefix) }
    secondaryFolderCursor[id] = nil
    lastFolderDiscovery[id] = nil
    lastProviderRequest[id] = nil
    discardSearchMailbox(uuid)
    accounts[id] = nil
    if accounts.isEmpty {
      timer?.cancel()
      timer = nil
      state.syncFailure = nil
      state.status = ""
    }
    transports[id] = nil
    try await repository.forgetAccount(uuid)
    // Forget local state without issuing remote deletes for a disconnected account.
    for copy in draftCopies.values.filter({ $0.draft.accountID == id }) {
      try await repository.remove(bucket: "draftcopy", key: copy.draft.id)
      try await repository.remove(bucket: "draft-append", key: copy.draft.id)
      draftCopies[copy.draft.id] = nil
    }
    for entry in entries.values.filter({ $0.draft.accountID == id }) {
      try await repository.remove(bucket: "outbox", key: entry.draft.id)
      try await repository.remove(bucket: "submission", key: entry.draft.id)
      entries[entry.draft.id] = nil
    }
    for f in flagIntents.values.filter({ $0.location.account == uuid }) {
      try await repository.remove(bucket: "flags", key: f.id)
      flagIntents[f.id] = nil
    }
    for label in labels.values.filter({ $0.account == id }) {
      try await repository.remove(bucket: "evaluation-v1", key: label.message)
      labels[label.message] = nil
    }
    roles[id] = nil
    indexedArchiveRoles[uuid] = nil
    markers = markers.filter { !$0.key.hasPrefix(id + "/") }
    try await repository.put(markers, bucket: "sync", key: "initial")
    try await repository.put(roles, bucket: "roles", key: "all")
    let attachmentCache = directory.appending(path: "Attachments").appending(path: uuid.uuidString)
    if FileManager.default.fileExists(atPath: attachmentCache.path) {
      try FileManager.default.removeItem(at: attachmentCache)
    }
    if account.settings.appleMailAccountID == nil { try environment.clearPassword(uuid) }
    for draft in state.drafts where draft.accountID == id {
      try await repository.remove(bucket: "draft", key: draft.id)
    }
    state.drafts.removeAll { $0.accountID == id }
    for r in state.rules where r.accountID == id {
      try await repository.remove(bucket: "rule", key: r.id)
    }
    state.rules.removeAll { $0.accountID == id }
    if state.selected?.accountID == id {
      selectionRequest = nil
      state.selected = nil
      state.conversation = []
      state.summary = ""
    }
    refreshState()
    try await list()
  }
  func refreshFolders(_ id: String, verifyingMoves: Bool = false) async throws {
    guard let existing = accounts[id] else { return }
    let remote = try await transport(id).folders()
    let names = remote.map(\.name)
    if verifyingMoves { try await recoverMoves(id, folders: names) }
    var heldFolders: [String] = []
    if let uuid = UUID(uuidString: id) {
      for old in existing.folders where !names.contains(old) {
        if try await hasPendingMove(id, folder: old) {
          heldFolders.append(old)
          continue
        }
        discardSearchMailbox(uuid, folder: old)
        try await repository.removeFolder(account: uuid, folder: old)
        let key = id + "/" + old
        headerBacklogs.remove(key)
        flagCursor[key] = nil
        lastSecondaryFolderCheck[key] = nil
        setSyncIssue(nil, account: id, operation: "cache/" + old)
        setSyncIssue(nil, account: id, operation: "headers/" + old)
      }
    }
    roles[id] = Dictionary(
      remote.compactMap { folder in
        folder.role.map {
          (folder.name, $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\\")))
        }
      }, uniquingKeysWith: { first, _ in first })
    try await repository.put(roles, bucket: "roles", key: "all")
    guard var latest = accounts[id] else { return }
    latest.folders = names + heldFolders
    accounts[id] = latest
    try await updateArchiveExclusions(latest)
    refreshState()
    try await repository.put(latest, bucket: "account", key: id)
  }
  func folderRole(_ folder: String, account: String) -> String {
    if accounts[account]?.settings.draftsFolder == folder { return "drafts" }
    if accounts[account]?.settings.sentFolder == folder { return "sent" }
    return roles[account]?[folder] ?? folder.lowercased()
  }
  func excludesArchive(_ folder: String, account: String) -> Bool {
    ["sent", "drafts", "trash", "deleted", "outbox", "spam", "junk"].contains(folderRole(folder, account: account))
  }
  func updateArchiveExclusions(_ mailbox: AccountMailbox) async throws {
    guard let account = UUID(uuidString: mailbox.id) else { return }
    let previous = indexedArchiveRoles[account] ?? [:]
    var current = [String: String]()
    for folder in mailbox.folders {
      let role = folderRole(folder, account: mailbox.id)
      current[folder] = role
      if previous[folder] != role {
        try await repository.setArchiveExcluded(excludesArchive(folder, account: mailbox.id),
                                                account: account, folder: folder)
        try await repository.setConversationFolderRole(account: account, folder: folder,
                                                       sent: role == "sent", draft: ["drafts", "outbox"].contains(role))
      }
    }
    indexedArchiveRoles[account] = current
  }
  func unsafeDestination(_ folder: String, account: String) -> Bool {
    ["trash", "deleted", "junk", "spam", "drafts", "sent", "outbox", "inbox", "all"].contains(
      folderRole(folder, account: account))
  }
  func scheduleSentRefresh(account: String) {
    guard let sent = roleFolder("sent", account: account), let mailbox = accounts[account] else { return }
    let secondaryFolders = mailbox.folders.filter { folderRole($0, account: account) != "inbox" }.sorted()
    guard let position = secondaryFolders.firstIndex(of: sent) else { return }
    secondaryFolderCursor[account] = position
    headerBacklogs.insert(account + "/" + sent)
    if !syncing { scheduleNextSync(after: .seconds(2)) }
  }

  func scheduleNextSync(after delay: Duration) {
    guard environment.schedulesBackgroundWork, !accounts.isEmpty else { return }
    timer?.cancel()
    timer = Task { [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      await self?.backgroundSync()
    }
  }

  func backgroundSync() async {
    do { try await sync(manual: false) } catch { state.status = error.localizedDescription }
  }

  func sync(manual: Bool = true) async throws {
    guard !accounts.isEmpty else { return }
    if let syncTask {
      // A click during a background pass gets a provider check even when its inbox was already visited.
      if manual { manualSyncRequested = true }
      try await syncTask.value
      return
    }
    scheduleRiskScan()
    syncing = true
    state.busy = true
    manualSyncRequested = manual
    let task = Task { @MainActor in
      var checkedAppleMail = false
      defer {
        self.syncing = false
        self.syncTask = nil
        self.state.busy = false
        self.state.syncProgress = nil
        self.scheduleNextSync(after: self.headerBacklogs.isEmpty && !checkedAppleMail ? Self.normalSyncInterval : .seconds(5))
        Task { await self.refreshThreadSummaryProgress() }
      }
      do {
        repeat {
          let isManual = self.manualSyncRequested
          self.manualSyncRequested = false
          let requestedProvider = try await self.syncPass(manual: isManual)
          checkedAppleMail = checkedAppleMail || requestedProvider
        } while self.manualSyncRequested
        if self.state.syncFailure != nil { self.state.syncFailure = nil }
      } catch {
        self.diagnose("Sync pass", error: error)
        self.state.syncFailure = error.localizedDescription
        throw error
      }
    }
    syncTask = task
    await refreshThreadSummaryProgress()
    try await task.value
  }

  private func syncPass(manual: Bool) async throws -> Bool {
    alertDeliveryFailed = false
    let mailboxes = state.accounts
    let passStarted = Date()
    diagnose("Sync pass", "\(manual ? "Manual" : "Background") · accounts=\(mailboxes.count)")
    var completed = 0
    state.syncProgress = "Checking inboxes · 0 of \(mailboxes.count)"
    // Each account can publish its newest headers as soon as its own transport responds.
    // Apple events and network calls suspend independently of other accounts on the main actor.
    let checks = mailboxes.map { mailbox in
      Task { @MainActor in
        let slice = await self.checkInbox(mailbox, manual: manual)
        completed += 1
        self.state.syncProgress = "Checking inboxes · \(completed) of \(mailboxes.count)"
        return slice
      }
    }
    var inboxes = [String: FolderSlice]()
    for check in checks {
      if let slice = await check.value { inboxes[slice.account] = slice }
    }
    try await retryPendingAlerts()
    try await list()
    for mailbox in mailboxes {
      try Task.checkCancellation()
      let id = mailbox.id
      // A second pass requested by the owner gets priority over the next batch of older mail.
      if manualSyncRequested { break }
      state.syncProgress = "Updating folders · \(mailbox.settings.name)"
      do {
        if manual || lastFolderDiscovery[id].map({ Date().timeIntervalSince($0) >= 300 }) != false {
          try await refreshFolders(id, verifyingMoves: true)
          lastFolderDiscovery[id] = Date()
          for folder in accounts[id]?.folders ?? [] where markers[id + "/" + folder] == nil {
            if folderRole(folder, account: id) != "inbox" { headerBacklogs.insert(id + "/" + folder) }
          }
        } else {
          try await recoverMoves(id, folders: accounts[id]?.folders ?? [])
        }
        setSyncIssue(nil, account: id, operation: "folders")
      } catch {
        setSyncIssue(error.localizedDescription, account: id, operation: "folders", cause: error)
        // A temporary folder-list error leaves the last known folders available offline.
      }
      // A verified, previously cached inbox snapshot is enough to hydrate incoming mail immediately.
      if let inbox = inboxes[id] { await maintainFolder(inbox) }
      let folders = accounts[id]?.folders ?? []
      let others = folders.filter { folderRole($0, account: id) != "inbox" }.sorted()
      guard !others.isEmpty else { continue }
      let start = (secondaryFolderCursor[id] ?? 0) % others.count
      var checked = 0
      for offset in others.indices {
        if manualSyncRequested || checked == 2 { break }
        let position = (start + offset) % others.count
        let folder = others[position]
        let key = id + "/" + folder
        // A fast follow-up can advance an import without rescanning a recently checked folder.
        if !manual, !headerBacklogs.contains(key), let lastCheck = lastSecondaryFolderCheck[key],
           lastCheck.duration(to: .now) < Self.normalSyncInterval { continue }
        checked += 1
        lastSecondaryFolderCheck[key] = .now
        secondaryFolderCursor[id] = (position + 1) % others.count
        state.syncProgress = "Updating \(mailbox.settings.name) · \(folder)"
        do {
          if let slice = try await syncHeaders(account: id, folder: folder) {
            await maintainFolder(slice)
          }
          setSyncIssue(nil, account: id, operation: "headers/" + folder)
        } catch {
          headerBacklogs.remove(key)
          setSyncIssue(folder + " · " + error.localizedDescription, account: id, operation: "headers/" + folder, cause: error)
        }
      }
    }
    for f in Array(flagIntents.values) where flagWrites[f.id] == nil {
      do {
        try await applyFlags(f)
        setSyncIssue(nil, account: f.location.account.uuidString, operation: "flags/" + f.id)
      } catch {
        setSyncIssue(error.localizedDescription, account: f.location.account.uuidString, operation: "flags/" + f.id, cause: error)
      }
    }
    await flushDrafts()
    await drainOutbox()
    try await list()
    state.status = syncIssues.values.sorted().first ??
      (mailboxes.isEmpty ? "" : headerBacklogs.isEmpty
        ? "Updated \(Date().formatted(date: .omitted, time: .shortened))"
        : "Inboxes checked · importing older mail")
    let background = environment.schedulesBackgroundWork
    Task { await self.processAnalysis(profileLimit: background ? 1 : 0, mailSummaryLimit: background ? 4 : 0) }
    if Set(accounts.keys) != Set(mailboxes.map(\.id)) { manualSyncRequested = true }
    diagnose("Sync pass", "Finished · issues=\(syncIssues.count) · mailboxes with pending headers=\(headerBacklogs.count)")
    return lastProviderRequest.values.contains { $0 >= passStarted }
  }

  private func checkInbox(_ mailbox: AccountMailbox, manual: Bool) async -> FolderSlice? {
    let id = mailbox.id
    let folder = mailbox.folders.first { folderRole($0, account: id) == "inbox" } ?? "INBOX"
    let providerDue = lastProviderRequest[id].map { Date().timeIntervalSince($0) >= 300 } ?? true
    if manual || providerDue, let apple = try? transport(id) as? AppleMailTransport {
      lastProviderRequest[id] = Date()
      do {
        try await apple.requestNewMail()
        setSyncIssue(nil, account: id, operation: "check")
      } catch {
        setSyncIssue(error.localizedDescription, account: id, operation: "check", cause: error)
      }
    }
    do {
      // Resolve an interrupted move before comparing inbox identities. Its guard intentionally
      // protects both locations from reconciliation until recovery has verified the outcome.
      if try await hasPendingMove(id, folder: folder) {
        if isAlertWorker { return nil }
        let folders = try await transport(id).folders()
        try await recoverMoves(id, folders: folders.map(\.name))
      }
      guard let inbox = try await syncHeaders(account: id, folder: folder) else { return nil }
      let checked = Date()
      var status = state.accountSync[id] ?? AccountSyncStatus()
      status.lastInboxCheck = checked
      status.remainingInboxHeaders = inbox.remaining
      state.accountSync[id] = status
      await rememberInboxCheck(accountID: id, at: checked)
      setSyncIssue(nil, account: id, operation: "inbox")
      diagnose("Inbox checked", "pending headers=\(inbox.remaining)", account: id)
      if !isAlertWorker { watchInbox(id) }
      return inbox
    } catch {
      headerBacklogs.remove(id + "/" + folder)
      setSyncIssue(error.localizedDescription, account: id, operation: "inbox", cause: error)
      return nil
    }
  }

  func checkAlertInboxes() async {
    let checks = accounts.values.map { mailbox in
      Task { @MainActor in
        if mailbox.settings.appleMailAccountID != nil && !self.mayCheckAppleMail() {
          self.setSyncIssue("Allow the notification helper to access Apple Mail in System Settings.",
                            account: mailbox.id, operation: "inbox")
          return
        }
        _ = await self.checkInbox(mailbox, manual: false)
      }
    }
    for check in checks { await check.value }
  }

  private func rememberInboxCheck(accountID: String, at date: Date) async {
    do {
      try await repository.put(date, bucket: "inbox-check", key: accountID)
      setSyncIssue(nil, account: accountID, operation: "checkpoint")
    } catch {
      setSyncIssue("The inbox was checked, but its check time could not be saved.", account: accountID, operation: "checkpoint", cause: error)
    }
  }

  func setSyncIssue(_ issue: String?, account: String, operation: String, cause: Error? = nil) {
    let prefix = account + "/"
    let key = prefix + operation
    guard issue != nil || syncIssues[key] != nil else { return }
    // Operation keys can contain private folder names or message IDs. Keep only the stage and standard role.
    let stage = String(operation.prefix { $0 != "/" })
    var label = ["cache", "headers", "folders", "check", "inbox", "flags", "drafts", "move", "checkpoint", "alerts"].contains(stage) ? stage : "account"
    if stage == "headers" || stage == "cache", let slash = operation.firstIndex(of: "/") {
      let folder = String(operation[operation.index(after: slash)...])
      label += " · " + diagnosticFolderRole(folder, account: account)
    }
    if issue != nil {
      diagnose("Sync issue", label, account: account, error: cause, failed: true)
    } else if syncIssues[key] != nil {
      diagnose("Sync recovered", label, account: account)
    }
    guard syncIssues[key] != issue else { return }
    syncIssues[key] = issue
    let visibleIssue = syncIssues.filter { $0.key.hasPrefix(prefix) }
      .sorted { $0.key < $1.key }.first?.value
    if state.accountSync[account]?.issue != visibleIssue {
      state.accountSync[account, default: .init()].issue = visibleIssue
    }
  }

  private func diagnosticFolderRole(_ folder: String, account: String) -> String {
    let role = folderRole(folder, account: account)
    return ["inbox", "sent", "drafts", "outbox", "archive", "trash", "junk"].contains(role) ? role : "other folder"
  }

  private func watchInbox(_ id: String) {
    guard environment.schedulesBackgroundWork, accounts[id]?.settings.appleMailAccountID == nil,
      idleTasks[id] == nil,
      let service = try? transport(id)
    else { return }
    idleTasks[id] = Task { [weak self] in
      defer { self?.idleTasks[id] = nil }
      do {
        while !Task.isCancelled, self?.accounts[id] != nil {
          try await service.waitForChanges(folder: "INBOX", timeout: 60)
          guard !Task.isCancelled else { return }
          await self?.backgroundSync()
          try await Task.sleep(for: .seconds(2))
        }
      } catch {
        if !Task.isCancelled { self?.diagnose("Inbox watch", "Reconnect on next check", account: id, error: error) }
      }
    }
  }

  private struct FolderSlice {
    let account: String
    let folder: String
    let validity: UInt32
    let flags: [UInt32]
    let remaining: Int
  }

  struct FolderSyncPlan: Sendable {
    let baseline: UInt32
    let headers: [UInt32]
    let pending: Int
    let flags: [UInt32]
    let nextOffset: Int
  }

  // Keep the full mailbox inventory on the generic executor. The UI actor only needs the
  // next small header and flag pages, even when a provider returns hundreds of thousands of UIDs.
  @concurrent static func planFolderSync(
    _ inventory: FolderInventory, account: UUID, folder: String, repository: any MailRepository,
    previous: ScopeMarker?, flagOffset: Int, linked: Bool, arrivalsOnly: Bool
  ) async throws -> FolderSyncPlan {
    let full = Set(inventory.uids)
    let baseline: UInt32
    if let previous, previous.validity == inventory.uidValidity { baseline = previous.highUID }
    else { baseline = full.max() ?? 0 }
    // Only the complete inventory is authoritative for deletion. Fetches are paged separately.
    let known = try await repository.reconcile(account: account, folder: folder,
                                               validity: inventory.uidValidity, uids: full)
    try Task.checkCancellation()
    let headerLimit = linked ? 64 : 128
    if arrivalsOnly {
      // The notification helper only fetches arrivals above this mailbox's original baseline.
      let fresh = full.filter { $0 > baseline && !known.contains($0) }
      return FolderSyncPlan(baseline: baseline, headers: Array(fresh.sorted(by: >).prefix(headerLimit)),
                            pending: fresh.count, flags: [], nextOffset: 0)
    }

    let pending = full.count - known.count
    let headerCount = min(pending, headerLimit)
    let start = min(flagOffset, max(0, known.count - 1))
    let end = min(start + (linked ? 32 : 128), known.count)
    var headers = [UInt32](), flags = [UInt32]()
    var skipped = 0
    var previousUID: UInt32?
    // Providers often return ordered UIDs. One adaptive sort preserves that advantage
    // across the header and flag pages. Stop once both pages have been found.
    for uid in inventory.uids.sorted(by: >) {
      guard previousUID != uid else { continue }
      previousUID = uid
      if known.contains(uid) {
        if skipped < start { skipped += 1 }
        else if flags.count < end - start { flags.append(uid) }
      } else if headers.count < headerCount {
        headers.append(uid)
      }
      if flags.count == end - start && headers.count == headerCount { break }
    }
    return FolderSyncPlan(baseline: baseline, headers: headers, pending: pending, flags: flags,
                          nextOffset: end == known.count ? 0 : end)
  }

  private func syncHeaders(account: String, folder: String) async throws -> FolderSlice? {
    guard let uuid = UUID(uuidString: account) else { return nil }
    let dotRole = folderRole(folder, account: account)
    // Permission may be granted, revoked or replaced while provider calls are suspended.
    // Only an inventory started under the current grant can establish its baseline or coverage.
    let inventoryGrant = dotGrants[account]
    var sameGrant: Bool { inventoryGrant != nil && dotGrants[account] == inventoryGrant }
    if sameGrant { dotChecks[account]?[dotRole] = nil }
    let server = try transport(account)
    let linked = server is any IdentityCheckedMailTransport
    let inventory = try await server.inventory(folder: folder)
    let key = account + "/" + folder
    guard try await !hasPendingMove(account, folder: folder) else {
      headerBacklogs.remove(key)
      return nil
    }
    if let previous = markers[key], previous.validity != inventory.uidValidity {
      discardSearchMailbox(uuid, folder: folder)
    }
    let plan = try await Self.planFolderSync(inventory, account: uuid, folder: folder, repository: repository,
      previous: markers[key], flagOffset: flagCursor[key] ?? 0, linked: linked, arrivalsOnly: isAlertWorker)
    if dotRole == "inbox", let inventoryGrant, sameGrant {
      try await repository.beginDotInventory(grant: inventoryGrant, folder: folder, validity: inventory.uidValidity,
                                             highUID: inventory.uids.max() ?? 0)
    }
    if markers[key]?.validity != inventory.uidValidity {
      markers[key] = ScopeMarker(validity: inventory.uidValidity, highUID: plan.baseline,
                                 linkedAt: linked ? Date() : nil)
      // Independent inbox checks may discover their baselines concurrently. Serialize full-map writes.
      let previousWrite = markerWrite
      let write = Task { @MainActor in
        _ = try? await previousWrite?.value
        try await self.repository.put(self.markers, bucket: "sync", key: "initial")
      }
      markerWrite = write
      do { try await write.value } catch { markers[key] = nil; throw error }
    }
    let baseline = plan.baseline
    let batch = plan.headers
    var remaining = plan.pending
    if !batch.isEmpty {
      try Task.checkCancellation()
      let messages = try await server.fetch(folder: folder, uidValidity: inventory.uidValidity, uids: batch, includeBody: false)
      for message in messages {
        let historical = message.uid <= baseline || (markers[key]?.linkedAt.map { message.date < $0 } ?? false)
        let enqueue = !historical && alertMode() != nil && folderRole(folder, account: account) == "inbox"
        let id = try await cache(message, in: MailLocation(uuid, folder, inventory.uidValidity, message.uid),
                                 body: false, historical: historical, enqueueAlert: enqueue,
                                 freshInboxInventory: dotRole == "inbox" && !historical && sameGrant)
        if enqueue && alertMode() == .all { await deliverPendingAlert(id) }
      }
      // A vanished message may be absent from FETCH. A later complete inventory reconciles it.
      remaining -= messages.count
      diagnose("Header import", "\(diagnosticFolderRole(folder, account: account)) · fetched=\(messages.count) · pending=\(remaining)", account: account)
      if remaining > 0 && !messages.isEmpty { headerBacklogs.insert(key) }
      else { headerBacklogs.remove(key) }
      if !isAlertWorker { try await list() }
    } else { headerBacklogs.remove(key) }

    flagCursor[key] = plan.nextOffset
    if sameGrant, remaining == 0, dotRole == "inbox" || dotRole == "sent" {
      dotChecks[account, default: [:]][dotRole] = Date()
    }
    return FolderSlice(account: account, folder: folder, validity: inventory.uidValidity,
                       flags: plan.flags, remaining: remaining)
  }

  private func maintainFolder(_ slice: FolderSlice) async {
    let id = slice.account
    let folder = slice.folder
    do {
      try await updateFlagsAndBodies(slice)
      setSyncIssue(nil, account: id, operation: "cache/" + folder)
    } catch {
      setSyncIssue(folder + " · " + error.localizedDescription, account: id, operation: "cache/" + folder, cause: error)
    }
  }

  private func updateFlagsAndBodies(_ slice: FolderSlice) async throws {
    let account = slice.account, folder = slice.folder
    guard let uuid = UUID(uuidString: account), !manualSyncRequested,
          try await !hasPendingMove(account, folder: folder) else { return }
    let server = try transport(account)
    let linked = server is any IdentityCheckedMailTransport
    if !slice.flags.isEmpty {
      // Folder maintenance runs one batch at a time. Ignore an older snapshot
      // for just the messages changed while this batch was in flight.
      flagChangesDuringRefresh = []
      defer { flagChangesDuringRefresh = nil }
      for m in try await server.fetch(folder: folder, uidValidity: slice.validity, uids: slice.flags, includeBody: false) {
        let location = MailLocation(uuid, folder, slice.validity, m.uid)
        guard let r = try await repository.byLocation(location) else { continue }
        if linked, try appleIdentity(r) != AppleMailMessageIdentity(
          messageID: m.messageID, subject: m.subject, sender: m.sender, date: m.date) {
          try await repository.forgetMessage(r.id, at: location)
          _ = try await cache(m, in: location, body: false, historical: true)
        } else {
          var references = linked ? m.references : []
          if r.isConversationSent, !r.isConversationDraft, folderRole(folder, account: account) == "sent",
             let parent = confirmedReplyParent(wireID: m.messageID, account: uuid) {
            // A provider can publish its copy before the outbox records the acknowledgement.
            references.append(parent)
          }
          if !references.isEmpty || (m.isDraft != nil && m.isDraft != r.conversationDraftFlag) {
            try await repository.enrichConversationHeaders(r.id, at: location, references: references,
                                                           draftFlag: m.isDraft)
          }
          if flagChangesDuringRefresh?.contains(r.id) != true, flagIntents[r.id] == nil,
             r.read != m.isRead || r.flagged != m.isFlagged {
            try await repository.updateFlags(r.id, read: m.isRead, flagged: m.isFlagged)
          }
        }
      }
    }
    let inbox = folder.caseInsensitiveCompare("INBOX") == .orderedSame
    let since =
      inbox ? Int64.min : Int64(Date().addingTimeInterval(-90 * 86400).timeIntervalSince1970)
    let quota = linked ? 3 : 12
    var missing = try await repository.missingBodies(account: uuid, folder: folder, since: .min,
                                                      historical: false, limit: quota)
    if missing.count < quota {
      let limit = min(quota - missing.count, linked ? 1 : 4)
      missing += try await repository.missingBodies(account: uuid, folder: folder, since: since,
                                                     historical: true, limit: limit)
    }
    var hadFailure = false
    for uid in missing {
      try Task.checkCancellation()
      if manualSyncRequested { break }
      guard let record = try await repository.byLocation(MailLocation(uuid, folder, slice.validity, uid)) else { continue }
      do { try await cacheMissingBody(record, from: server) }
      catch is CancellationError { throw CancellationError() }
      catch {
        diagnose("Body fetch", "Deferred for retry", account: account, item: record.id, error: error)
        try await repository.deferArchive(record.id, until: Date().addingTimeInterval(15 * 60))
        hadFailure = true
      }
    }
    if hadFailure { throw StoreError("A message could not be cached and will be retried.") }
  }

  // Only passive sync may discover a replacement. Opening, replying or acting on an
  // existing local ID must still fail if Mail now has a different message there.
  private func cacheMissingBody(_ record: IndexedMessage, from server: any MailTransport) async throws {
    do { _ = try await hydrate(record) }
    catch let error as MailTransportError {
      switch error {
      case .staleMailbox, .missingMessage: break
      default: throw error
      }
      guard let checked = server as? any IdentityCheckedMailTransport else { throw error }
      let location = record.location
      let account = location.account.uuidString
      try Task.checkCancellation()
      guard let header = try await checked.fetch(folder: location.folder, uidValidity: location.validity,
                                                 uids: [location.uid], includeBody: false).first else {
        // A move or deletion can race the download. Only the next full inventory can remove the row.
        diagnose("Body fetch", "Message absent on recheck", account: account, item: record.id)
        return
      }
      let identity = AppleMailMessageIdentity(messageID: header.messageID, subject: header.subject,
                                               sender: header.sender, date: header.date)
      guard try identity != appleIdentity(record) else { throw error }
      let body = try await checked.fetch(folder: location.folder, uidValidity: location.validity,
                                         uid: location.uid, includeBody: true, expecting: identity)
      try Task.checkCancellation()
      guard try await !hasPendingMove(account, folder: location.folder),
            let current = try await repository.byLocation(location), current.id == record.id,
            !current.complete, !operationIDs.contains(record.id) else { return }
      // As in the flag refresh, a reused Mail record gets a new local ID and no arrival alert.
      try await repository.forgetMessage(record.id, at: location)
      _ = try await cache(body, in: location, body: true, historical: true)
      diagnose("Body fetch", "Refreshed changed header", account: account)
    }
  }

  @discardableResult func cache(
    _ m: RemoteMessage, in location: MailLocation, body: Bool, historical: Bool, id: String = UUID().uuidString,
    enqueueAlert: Bool = false, freshInboxInventory: Bool = false
  ) async throws -> String {
    var header = MailHeader(
      to: m.to, cc: m.cc, replyTo: m.replyTo, messageID: m.messageID, references: m.references)
    let role = folderRole(location.folder, account: location.account.uuidString)
    if role == "sent" {
      header.bcc = m.bcc
    }
    let thread =
      m.references.first ?? m.messageID ?? "\(location.folder)/\(location.validity)/\(location.uid)"
    var record = IndexedMessage(
      id: id, location: location, timestamp: Int64(m.date.timeIntervalSince1970), sender: m.sender,
      subject: m.subject,
      snippet: String(m.text.prefix(200)), thread: thread, read: m.isRead, flagged: m.isFlagged,
      historical: historical, complete: body, header: try JSONEncoder().encode(header))
    record.archiveExcluded = excludesArchive(location.folder, account: location.account.uuidString)
    record.freshInboxInventory = freshInboxInventory
    record.isConversationSent = role == "sent"
    record.conversationDraftFlag = m.isDraft
    record.isConversationDraft = ["drafts", "outbox"].contains(role) || m.isDraft == true
    if record.isConversationSent, !record.isConversationDraft {
      record.localReplyParentID = confirmedReplyParent(wireID: m.messageID, account: location.account)
    }
    let encoded =
      body
      ? try await Task.detached(priority: .utility) { try PropertyListEncoder().encode(m) }.value
      : nil
    let isReceipt = body ? try await stageUnsubscribeReceipt(m, location: location) : false
    let id = try await repository.upsert(record, body: encoded, text: body ? m.text : "",
                                         enqueueAlert: enqueueAlert && !record.isConversationDraft && !record.isConversationSent)
    if body, let row = try await repository.message(id), row.needsRiskBackfill {
      try await updateCachedRisk(row, message: m)
    }
    if body
      && ["sent", "drafts", "trash", "outbox"].contains(
        folderRole(location.folder, account: location.account.uuidString)),
      let row = try await repository.message(id)
    {
      let stored = assessment(row)
      _ = try await repository.finishAnalysis(
        row, result: JSONEncoder().encode(stored), attention: stored.correction?.attention ?? false,
        review: stored.correction?.review ?? row.review,
        riskBand: stored.band(complete: m.bodyIssue == nil), smartTags: [], revision: row.analysisRevision,
        archive: false)
    }
    if body, let key = await contentKey(m),
      let correction = try await repository.value(
        Correction.self, bucket: "corrected-" + location.account.uuidString, key: key)
    {
      try await applyCorrection(correction, to: id)
    }
    if isReceipt && !isAlertWorker { try await consumeUnsubscribeReceipt(m, id: id, location: location) }
    return id
  }

  // Direct SMTP uses the draft UUID as the local part of its wire ID. Only a
  // confirmed same-account Sent copy may use the associated reply instruction.
  private func confirmedReplyParent(wireID: String?, account: UUID) -> String? {
    guard let wireID, wireID.first == "<", let at = wireID.firstIndex(of: "@"),
      let id = UUID(uuidString: String(wireID[wireID.index(after: wireID.startIndex)..<at])),
      let entry = entries[id.uuidString] ?? entries[id.uuidString.lowercased()], entry.smtpMessageID == wireID,
      entry.draft.accountID == account.uuidString, [.accepted, .savingCopy, .done].contains(entry.phase)
    else { return nil }
    return entry.replyParentMessageID
  }

  func hydrate(_ r: IndexedMessage) async throws -> RemoteMessage {
    if let data = try await repository.body(r.id) {
      return try await Task.detached(priority: .userInitiated) {
        try PropertyListDecoder().decode(RemoteMessage.self, from: data)
      }.value
    }
    let l = r.location
    let server = try transport(l.account.uuidString)
    let m: RemoteMessage
    if let checked = server as? any IdentityCheckedMailTransport {
      m = try await checked.fetch(folder: l.folder, uidValidity: l.validity, uid: l.uid,
                                  includeBody: true, expecting: appleIdentity(r))
    } else if let fetched = try await server.fetch(
        folder: l.folder, uidValidity: l.validity, uids: [l.uid], includeBody: true
      ).first {
      m = fetched
    } else {
      throw StoreError("The server no longer has this message. Refresh the mailbox.")
    }
    guard try await repository.message(r.id)?.location == l else {
      throw StoreError("This message changed while it was loading.")
    }
    _ = try await cache(m, in: l, body: true, historical: r.historical)
    return m
  }
}
