import AppKit
import CryptoKit
import Foundation
import MailIntelligence
import MailStore
import MailTransportKit
import UserNotifications

public typealias ReplyTurn = MailIntelligence.ReplyTurn

public struct ReplySuggestion: Equatable, Sendable {
  public let body: String
  public let notices: [String]

  public init(body: String, notices: [String]) {
    self.body = body
    self.notices = notices
  }
}

struct ConnectedMailboxMatches {
  let account: UUID
  let folder: String
  let validity: UInt32
  var uids: [UInt32]
  var match: MailUIDMatch { MailUIDMatch(validity: validity, uids: uids) }
}

extension MailClient {
  /// Mailbox UIDs identify a message only while its account, folder and UIDVALIDITY survive.
  func discardSearchMailbox(_ account: UUID, folder: String? = nil) {
    guard serverSearchRequest != nil || !serverMatches.isEmpty else { return }
    let id = account.uuidString
    switch scope {
    case .folder(let selected, let path):
      guard id == selected, folder == nil || folder == path else { return }
    case .accountInbox(let selected):
      guard id == selected, folder == nil || folder?.lowercased() == "inbox" else { return }
    case .inbox:
      guard folder == nil || folder?.lowercased() == "inbox" else { return }
    case .all: break
    default: return
    }
    serverSearchRequest = nil
    serverMatches.removeAll { $0.account == account && (folder == nil || folder == $0.folder) }
    listGeneration += 1
  }

  func list() async throws {
    listGeneration += 1
    let generation = listGeneration
    let filter: MailFilter
    switch scope {
    case .attention: filter = .attention
    case .annoyance: filter = .annoyance
    case .review: filter = .review
    case .inbox: filter = .inbox
    case .accountInbox(let account):
      guard let uuid = UUID(uuidString: account) else {
        state.messages = []
        state.hasMore = false
        return
      }
      filter = .accountInbox(uuid)
    case .all: filter = .all
    case .safeMail: filter = .risk(.safe)
    case .suspiciousMail: filter = .risk(.suspicious)
    case .scamMail: filter = .risk(.scam)
    case .smartTag(let tag): filter = .tag(tag)
    case .flagged: filter = .flagged
    case .folder(let account, let path):
      guard let uuid = UUID(uuidString: account) else {
        state.messages = []
        state.hasMore = false
        return
      }
      filter = .folder(uuid, path)
    case .drafts:
      var remote = [MessageItem]()
      let managed = Set(draftCopies.values.map(\.location))
      for account in state.accounts {
        guard account.settings.appleMailAccountID == nil,
          let folder = roleFolder("drafts", account: account.id),
          let uuid = UUID(uuidString: account.id)
        else { continue }
        let cached = try await repository.page(
          filter: .folder(uuid, folder), search: query, limit: limit + 1)
        remote.append(contentsOf: cached.filter { !managed.contains($0.location) }.map(item))
      }
      guard generation == listGeneration else { return }
      state.serverDrafts = remote.sorted { $0.date > $1.date }
      state.messages = []
      state.hasMore = false
      return
    case .outbox:
      state.messages = []
      state.hasMore = false
      return
    }
    let count = limit, risk = listRisk, sort = listSort
    let matches = serverMatches.map {
      MailFolderMatch(account: $0.account, folder: $0.folder, matching: $0.match)
    }
    let rows = try await repository.conversationPage(filter: filter, search: query, limit: count + 1,
      risk: risk, sort: sort, serverMatches: matches)
    var missingHeaders = false
    for mailbox in serverMatches {
      guard generation == listGeneration else { return }
      if try await !repository.uncachedSearchUIDs(account: mailbox.account, folder: mailbox.folder,
        matching: mailbox.match, limit: 1).isEmpty {
        missingHeaders = true
        break
      }
    }
    guard generation == listGeneration else { return }
    moreServerHeaders = missingHeaders
    state.hasMore = rows.count > count || (missingHeaders && risk == nil)
    state.messages = rows.prefix(count).map(item)
    state.connectedSearchNote = missingHeaders
      ? (risk == nil ? "Showing indexed matches. Load more to check additional headers."
                     : "More matches are unindexed. Choose All risks to load their headers.")
      : nil
    if let anchor = state.selected?.id, selectionRequest == anchor {
      try await refreshConversation(anchorID: anchor, listRequest: generation)
    }
  }

  func searchConnectedMailboxes() async throws {
    let text = query
    guard !text.isEmpty else { return }
    let targets: [(String, String)]
    func inbox(_ account: String) -> String {
      accounts[account]?.folders.first { $0.caseInsensitiveCompare("INBOX") == .orderedSame } ?? "INBOX"
    }
    switch scope {
    case .folder(let account, let path): targets = accounts[account] == nil ? [] : [(account, path)]
    case .all:
      targets = accounts.flatMap { account, mailbox in mailbox.folders.map { (account, $0) } }
    case .inbox: targets = accounts.keys.map { ($0, inbox($0)) }
    case .accountInbox(let account): targets = accounts[account] == nil ? [] : [(account, inbox(account))]
    default: return
    }
    guard
      !text.split(whereSeparator: \.isWhitespace).contains(where: {
        $0.hasPrefix("after:") || $0.hasPrefix("before:") || $0.hasPrefix("from:")
      })
    else {
      throw StoreError(
        "Use plain search text for a server search. Local search supports sender and date filters.")
    }
    let request = UUID()
    serverSearchRequest = request
    var matches = [ConnectedMailboxMatches]()
    for (account, folder) in targets {
      guard serverSearchRequest == request, let uuid = UUID(uuidString: account) else { return }
      try Task.checkCancellation()
      let server = try transport(account)
      let result = try await server.search(folder: folder, text: text)
      if !result.uids.isEmpty {
        matches.append(.init(account: uuid, folder: folder, validity: result.uidValidity,
                             uids: Set(result.uids).sorted()))
      }
    }
    guard serverSearchRequest == request else { return }
    try await importSearchHeaders(for: matches, request: request)
    guard serverSearchRequest == request else { return }
    try await list()
    guard serverSearchRequest == request else { return }
    state.status = "Searched local mail and \(targets.count) server mailboxes."
  }

  /// Bound network work across every account together. The ordering is always
  /// computed from indexed timestamps and assessments, never inferred from UIDs.
  func importSearchHeaders(for inventories: [ConnectedMailboxMatches], request: UUID) async throws {
    var updated = inventories, remaining = 100
    for (index, mailbox) in inventories.enumerated() {
      guard serverSearchRequest == request else { return }
      try Task.checkCancellation()
      let allowance = max(1, remaining / (inventories.count - index))
      let ordered = listSort == .oldest ? mailbox.uids : Array(mailbox.uids.reversed())
      let ids = try await repository.uncachedSearchUIDs(account: mailbox.account, folder: mailbox.folder,
        matching: MailUIDMatch(validity: mailbox.validity, uids: ordered), limit: allowance)
      guard !ids.isEmpty else { continue }
      guard serverSearchRequest == request else { return }
      let server = try transport(mailbox.account.uuidString)
      let messages = try await server.fetch(folder: mailbox.folder, uidValidity: mailbox.validity,
                                            uids: ids, includeBody: false)
      let requested = Set(ids)
      var absent = requested
      for message in messages where requested.contains(message.uid) {
        guard serverSearchRequest == request else { return }
        let location = MailLocation(mailbox.account, mailbox.folder, mailbox.validity, message.uid)
        _ = try await cache(message, in: location, body: false, historical: true)
        absent.remove(message.uid)
      }
      // A message may have been expunged after SEARCH. Do not retry its missing
      // header on every Load More. A new explicit search replaces this snapshot.
      if !absent.isEmpty { updated[index].uids.removeAll { absent.contains($0) } }
      remaining -= ids.count
      if remaining == 0 { break }
    }
    guard serverSearchRequest == request else { return }
    serverMatches = updated
  }
  func item(_ r: IndexedMessage) -> MessageItem {
    let header = try? JSONDecoder().decode(MailHeader.self, from: r.header)
    var m = MessageItem()
    m.id = r.id
    m.accountID = r.location.account.uuidString
    m.folder = r.location.folder
    m.conversationID = m.accountID + (r.isAnnoyanceHeld ? "/held/" : "/mail/") + r.thread
    m.conversationCount = r.conversationCount
    m.isConversationSent = r.isConversationSent
    m.sender = r.sender
    m.senderAddress = Self.address(r.sender)
    m.replyTo = header?.replyTo.first ?? ""
    m.recipients = header?.to.joined(separator: ", ") ?? ""
    m.cc = header?.cc.joined(separator: ", ") ?? ""
    if r.isConversationSent {
      m.bccRecipients = header?.bcc?.joined(separator: ", ")
    } else if let service = header?.authenticationService,
              service == accounts[m.accountID]?.settings.trustedAuthService {
      m.authenticatedSenderDomain = header?.authenticatedSenderDomain
      m.domainAuthenticationService = service
    }
    m.subject = r.subject
    m.date = Date(timeIntervalSince1970: Double(r.timestamp))
    m.snippet = r.snippet
    m.isRead = r.read
    m.isFlagged = r.flagged
    m.needsAttention = r.attention
    m.isPriorityForList = r.isPriorityForList
    m.requiresReview = r.review
    m.isAnnoyanceListed = r.isAnnoyanceListed
    m.isAnnoyanceHeld = r.isAnnoyanceHeld
    // Keep previous warnings visible while the local sender checks catch up.
    m.riskBand = r.needsRiskBackfill && r.riskBand == .safe ? nil : r.riskBand
    m.smartTags = r.needsRiskBackfill ? [] : r.smartTags
    m.analysisRevision = r.analysisRevision
    m.archiveExcluded = r.archiveExcluded
    let a = assessment(r)
    if let result = a.result {
      m.risk = result.risk.rawValue
      m.importance = result.importance.rawValue
      let reviewReasons = result.hasOnlyRoutineFilingHold && m.riskBand == .safe ? [] : result.reviewReasons
      m.explanation = ([result.explanation] + reviewReasons).filter { !$0.isEmpty }.joined(separator: " ")
      m.category = result.category
      let destinations = Set(
        state.rules.filter {
          $0.matches(r, senderAddress: Self.address(r.sender), category: result.category)
        }.map(\.destination))
      let existing = accounts[m.accountID]?.folders.first {
        $0.caseInsensitiveCompare(result.category) == .orderedSame
      }
      m.proposedFolder =
        destinations.count == 1 ? destinations.first! : (existing ?? result.category)
      m.analysisSource = result.source.rawValue
    }
    if a.correction != nil { m.explanation = "Your correction takes precedence. " + m.explanation }
    return m
  }
  static func address(_ raw: String) -> String {
    if let start = raw.lastIndex(of: "<"), let end = raw.lastIndex(of: ">"), start < end {
      return String(raw[raw.index(after: start)..<end])
    }
    return raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  func openMessage(_ id: String) async throws {
    selectionGeneration += 1
    let generation = selectionGeneration
    if selectionRequest != id {
      state.selected = nil
      state.conversation = []
    }
    selectionRequest = id
    state.summary = ""
    let row = try await required(id)
    guard generation == selectionGeneration, canDisplaySelection(row) else { return }
    var detail: MessageItem
    do {
      detail = try await messageDetail(row)
    } catch {
      try Task.checkCancellation()
      guard generation == selectionGeneration, selectionRequest == id else { return }
      // An unavailable body must not hide the rest of an already indexed conversation.
      guard try await repository.conversationMembers(row).count > 1 else { throw error }
      detail = item(row)
      detail.bodyLoadError = error.localizedDescription
    }
    // Hydration can supply the first verified parent and merge two conversations.
    let latest = try await required(id)
    let members = try await repository.conversationMembers(latest).map(item)
    guard generation == selectionGeneration, let anchor = members.first(where: { $0.id == id }),
          canDisplaySelection(id: id, held: anchor.isAnnoyanceHeld) else { return }
    state.conversation = members
    state.selected = applyingConversation(anchor, to: detail)
    if row.thread != latest.thread || state.messages.contains(where: {
      $0.id == id && ($0.conversationCount != members.count || $0.conversationID != anchor.conversationID)
    }) { try await list() }
  }

  private func applyingConversation(_ member: MessageItem, to detail: MessageItem) -> MessageItem {
    // Sync and triage may change this header while its body stays on screen.
    var result = member
    result.body = detail.body
    result.htmlBody = detail.htmlBody
    result.bodyLoadError = detail.bodyLoadError
    result.bodyIssue = detail.bodyIssue
    if let issue = detail.bodyIssue {
      result.explanation = [member.explanation, issue].filter { !$0.isEmpty }.joined(separator: " ")
    }
    result.attachments = detail.attachments
    if let domain = authenticatedDomain(for: detail), !member.isConversationSent {
      result.authenticatedSenderDomain = domain
      result.domainAuthenticationService = detail.domainAuthenticationService
    }
    result.isServerDraft = detail.isServerDraft
    result.unsubscribeListID = detail.unsubscribeListID
    result.unsubscribeRouteKey = detail.unsubscribeRouteKey
    result.unsubscribeAvailable = detail.unsubscribeAvailable && member.folder == detail.folder
    return result
  }

  /// Replace only the header timeline during a sync or action. Each card loads its own body.
  private func refreshConversation(anchorID: String, listRequest: Int) async throws {
    let generation = selectionGeneration
    let row = try await repository.message(anchorID)
    guard listRequest == listGeneration, generation == selectionGeneration, selectionRequest == anchorID else { return }
    guard let row else {
      selectionRequest = nil
      state.selected = nil
      state.conversation = []
      state.summary = ""
      return
    }
    guard canDisplaySelection(row) else { return }
    let members = try await repository.conversationMembers(row).map(item)
    guard listRequest == listGeneration, generation == selectionGeneration, selectionRequest == anchorID,
          let detail = state.selected, detail.id == anchorID,
          let anchor = members.first(where: { $0.id == anchorID }),
          canDisplaySelection(id: anchorID, held: anchor.isAnnoyanceHeld) else { return }
    if members != state.conversation { state.conversation = members }
    let updated = applyingConversation(anchor, to: detail)
    if updated != detail { state.selected = updated }
  }

  /// Fetch a visible card without replacing the selected mailbox row or the cited message.
  public func conversationMessage(_ id: String, anchorID: String) async throws -> MessageItem {
    guard selectionRequest == anchorID, state.selected?.id == anchorID,
          state.conversation.contains(where: { $0.id == id }) else { throw CancellationError() }
    let row = try await required(id)
    let anchor = try await required(anchorID)
    guard selectionRequest == anchorID, canDisplaySelection(anchor),
          row.location.account == anchor.location.account, row.thread == anchor.thread,
          row.isAnnoyanceHeld == anchor.isAnnoyanceHeld else { throw CancellationError() }
    let detail = try await messageDetail(row)
    let latest = try await required(id)
    if latest.thread != row.thread || (!row.complete && latest.complete) { try await list() }
    let currentAnchor = try await required(anchorID)
    try Task.checkCancellation()
    guard selectionRequest == anchorID, canDisplaySelection(currentAnchor),
          latest.location == row.location, latest.location.account == currentAnchor.location.account,
          latest.thread == currentAnchor.thread, latest.isAnnoyanceHeld == currentAnchor.isAnnoyanceHeld,
          let member = state.conversation.first(where: { $0.id == id }) else { throw CancellationError() }
    var current = item(latest)
    current.conversationID = member.conversationID
    current.conversationCount = member.conversationCount
    current.isConversationSent = member.isConversationSent
    let result = applyingConversation(current, to: detail)
    if id == anchorID { state.selected = result }
    return result
  }

  private func messageDetail(_ r: IndexedMessage) async throws -> MessageItem {
    let remote = try await hydrate(r)
    if r.needsRiskBackfill { try await updateCachedRisk(r, message: remote) }
    let dir = directory.appending(path: "Attachments").appending(
      path: r.location.account.uuidString
    ).appending(path: r.id)
    let attachments = try await Task.detached {
      try remote.attachments.enumerated().map { index, file in
        let base = dir.appending(path: String(index))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let name = String(
          file.name.split(whereSeparator: { "/\\:".contains($0) }).last ?? "Attachment")
        let fileURL = base.appending(
          path: name.isEmpty || name == "." || name == ".."
            ? "Attachment" : String(name.prefix(160)))
        try file.data.write(to: fileURL, options: .atomic)
        var a = AttachmentItem()
        a.name = file.name
        a.mimeType = file.mimeType
        a.byteCount = file.data.count
        a.localURL = fileURL
        return a
      }
    }.value
    let latest = try await required(r.id)
    guard latest.location == r.location else { throw StoreError("This message moved while it was loading.") }
    var m = item(latest)
    m.isServerDraft =
      accounts[r.location.account.uuidString]?.settings.appleMailAccountID == nil && remote.isDraft == true
      && folderRole(r.location.folder, account: r.location.account.uuidString) == "drafts"
    m.body = remote.text
    m.htmlBody = remote.htmlBody
    if !m.isConversationSent, let service = accounts[m.accountID]?.settings.trustedAuthService {
      m.authenticatedSenderDomain = await Task.detached(priority: .userInitiated) {
        remote.authenticatedSenderDomain(trusting: [service])
      }.value
      m.domainAuthenticationService = service
    }
    let unsubscribe = await Task.detached(priority: .userInitiated) { remote.unsubscribeOptions }.value
    m.unsubscribeListID = unsubscribe.listID
    m.unsubscribeRouteKey = unsubscribe.routeKey
    m.unsubscribeAvailable = canUnsubscribe(latest, remote: remote, options: unsubscribe)
    m.attachments = attachments
    m.bodyIssue = remote.bodyIssue
    return m
  }
  private func canDisplaySelection(_ row: IndexedMessage) -> Bool {
    canDisplaySelection(id: row.id, held: row.isAnnoyanceHeld)
  }
  private func canDisplaySelection(id: String, held: Bool) -> Bool {
    guard selectionRequest == id else { return false }
    guard held == (scope == .annoyance) else {
      selectionRequest = nil
      state.selected = nil
      state.conversation = []
      state.summary = ""
      return false
    }
    return true
  }
  func refreshAnnoyanceList() async throws {
    state.annoyanceRules = try await repository.annoyanceRules()
    try await list()
    if let id = selectionRequest { try await openMessage(id) }
  }
  func refreshVisible(_ id: String) async throws {
    try await list()
    if selectionRequest == id { try await openMessage(id) }
  }
  /// Mail from several accounts can leave this Mac only through a provider they all selected.
  func aiSettings(for ids: Set<String>) -> AISettings {
    let modes = Set(ids.map { accounts[$0]?.settings.mode ?? .local })
    let mode: MailIntelligence.AIMode
    switch modes {
    case [.hybrid]: mode = .hybrid
    case [.codex]: mode = .codex
    default: mode = .localOnly
    }
    return AISettings(mode: mode, monthlyBudgetUSD: preferences.budget, cloudModel: preferences.model)
  }
  func apiKey(for settings: AISettings) -> String? {
    guard settings.mode == .hybrid else { return nil }
    return try? environment.getPassword(Self.apiKeyID)
  }
  func contentKey(_ message: RemoteMessage) async -> String? {
    guard let raw = message.raw else { return nil }
    return await Task.detached(priority: .utility) {
      SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    }.value
  }

  func evidence(_ r: IndexedMessage) async throws -> MessageEvidence {
    let m = try await hydrate(r)
    let trusted = accounts[r.location.account.uuidString]?.settings.trustedAuthService
    return await Task.detached(priority: .utility) {
      Self.evidence(m, id: r.id, trustedService: trusted)
    }.value
  }
  nonisolated static func evidence(_ m: RemoteMessage, id: String, trustedService: String?) -> MessageEvidence {
    let trusted = trustedService?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let signals = m.securitySignals(
      trustingAuthenticationServices: trusted.isEmpty ? [] : [trusted])
    return MessageEvidence(
      id: id, sender: m.senderForTriage, subject: m.subject, body: m.text,
      attachments: m.attachments.map { EvidenceAttachment(mimeType: $0.mimeType, data: $0.data) },
      incomplete: m.bodyIssue != nil, securitySignals: signals, linkHosts: m.linkHosts,
      receivedAt: m.date, hasMailingListHeaders: m.hasMailingListHeaders)
  }
  func authorization(_ ids: Set<String>, for settings: AISettings,
                     validWhen: @escaping @MainActor @Sendable () -> Bool = { true }) -> CloudAuthorization {
    { [weak self] in
      await MainActor.run {
        guard let self, validWhen() else { return nil }
        let current = self.aiSettings(for: ids)
        guard current.mode != .localOnly, current.mode == settings.mode,
          current.mode != .hybrid || (current.cloudModel == settings.cloudModel && self.apiKey(for: current) != nil)
        else { return nil }
        return current
      }
    }
  }
  func notify(_ r: IndexedMessage) async {
    guard UserDefaults.standard.bool(forKey: "Daymail.alerts.enabled") else { return }
    let center = UNUserNotificationCenter.current()
    let settings = await center.notificationSettings()
    guard settings.authorizationStatus == .authorized else { return }
    guard let latest = await currentMessageForNotification(r) else { return }
    let content = UNMutableNotificationContent()
    content.title = latest.sender
    content.body = latest.subject
    try? await center.add(UNNotificationRequest(identifier: r.id, content: content, trigger: nil))
  }
  // Rules and assessments can change while waiting for inference and notification authorization.
  func currentMessageForNotification(_ candidate: IndexedMessage) async -> IndexedMessage? {
    guard let latest = try? await repository.message(candidate.id), latest.location == candidate.location,
      !latest.isAnnoyanceHeld else { return nil }
    return latest
  }
  func summarize(_ id: String) async throws {
    let r = try await required(id)
    let accountID = r.location.account.uuidString
    let settings = aiSettings(for: [accountID])
    let prompt = accounts[accountID]?.settings.summaryBasePrompt
    let conversation = try await repository.thread(r)
    var evidenceList = [MessageEvidence]()
    for m in conversation.prefix(8).reversed() { evidenceList.append(try await evidence(m)) }
    let current: @MainActor @Sendable () -> Bool = { [weak self] in
      guard let self, let account = self.accounts[accountID] else { return false }
      return account.settings.summaryBasePrompt == prompt && self.aiSettings(for: [accountID]).mode == settings.mode
    }
    let answer = await intelligence.summarize(
      messages: evidenceList, settings: settings, apiKey: apiKey(for: settings),
      authorizeCloud: authorization([accountID], for: settings, validWhen: current),
      basePrompt: prompt)
    if selectionRequest == id, current() {
      state.summary =
        answer.text + (conversation.count > 8 ? "\nBased on the latest 8 messages." : "")
    }
    try await refreshAI()
  }
  /// Generates a preview only; inserting, saving and sending remain explicit composer actions.
  public func suggestReply(to id: String, accountID: String) async throws -> String {
    try await suggestReply(to: id, accountID: accountID, draftBody: "", turns: [], instruction: "").body
  }

  public func suggestReply(
    to id: String, accountID: String, draftBody: String, turns: [ReplyTurn], instruction: String
  ) async throws -> ReplySuggestion {
    try Task.checkCancellation()
    if !started { try await start() }
    let record = try await required(id)
    guard record.location.account.uuidString == accountID, accounts[accountID] != nil else {
      throw StoreError("Choose the original message’s account to suggest a reply.")
    }
    let prompt = accounts[accountID]?.settings.replyBasePrompt
    let settings = aiSettings(for: [accountID])
    // Load the target first. Hydration can discover threading headers the index didn't have.
    try Task.checkCancellation()
    var target = try await evidence(record)
    try Task.checkCancellation()
    let updated = try await required(id)
    guard updated.location == record.location else { throw StoreError("The reply target has moved.") }
    let conversation = try await repository.conversationMembers(updated)
    guard let targetIndex = conversation.firstIndex(where: { $0.id == id }) else {
      throw StoreError("The reply target is no longer in this conversation.")
    }
    target.replyAuthor = conversation[targetIndex].isConversationSent ? .owner : .correspondent
    let trusted = accounts[accountID]?.settings.trustedAuthService
    let previous = conversation[..<targetIndex].suffix(7)
    var messages = [MessageEvidence]()
    for row in previous {
      try Task.checkCancellation()
      guard let data = try await repository.body(row.id) else { continue }
      let cached = await Task.detached(priority: .userInitiated) { () -> MessageEvidence? in
        guard let remote = try? PropertyListDecoder().decode(RemoteMessage.self, from: data) else { return nil }
        var evidence = Self.evidence(remote, id: row.id, trustedService: trusted)
        evidence.replyAuthor = row.isConversationSent ? .owner : .correspondent
        return evidence
      }.value
      if let cached { messages.append(cached) }
    }
    let skippedHistory = previous.count - messages.count
    messages.append(target)
    let current: @MainActor @Sendable () -> Bool = { [weak self] in
      guard let self, let account = self.accounts[accountID] else { return false }
      let latest = self.aiSettings(for: [accountID])
      return account.settings.replyBasePrompt == prompt && latest.mode == settings.mode
        && (settings.mode != .hybrid || latest.cloudModel == settings.cloudModel)
    }
    try Task.checkCancellation()
    let answer = await intelligence.suggestReply(
      messages: messages, settings: settings,
      apiKey: apiKey(for: settings),
      authorizeCloud: authorization([accountID], for: settings, validWhen: current), basePrompt: prompt,
      draftBody: draftBody, turns: turns, instruction: instruction)
    if settings.mode != .localOnly { try await refreshAI() }
    try Task.checkCancellation()
    guard current() else {
      throw StoreError("Account context changed. Request a new reply suggestion.")
    }
    guard answer.source != .review, !answer.citations.isEmpty else { throw StoreError(answer.text) }
    var notices = answer.replyNotices ?? []
    if skippedHistory > 0 {
      notices.append("Some earlier messages were unavailable in the local cache and were left out of this suggestion.")
    }
    return ReplySuggestion(body: answer.text, notices: notices)
  }
  func chat(_ q: String, account: String?, continuing: [String]) async throws {
    guard !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    let filter: MailFilter = account.flatMap(UUID.init(uuidString:)).map(MailFilter.account) ?? .all
    let stop: Set<String> = [
      "the", "what", "with", "that", "about", "when", "from", "have", "show", "most", "recent",
      "latest", "mail", "emails", "messages", "find", "summarize", "which", "need", "does", "this",
      "mein", "meine", "welche", "welcher", "ist", "gibt", "und", "der", "die", "das", "von", "mir",
    ]
    let terms = q.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter {
      $0.count >= 3 && !stop.contains($0)
    }
    var matched: [String: (IndexedMessage, Int)] = [:]
    for term in Set(terms.prefix(12)) {
      for r in try await repository.page(filter: filter, search: term, limit: 40) {
        matched[r.id] = (r, (matched[r.id]?.1 ?? 0) + 1)
      }
    }
    var rows = matched.values.sorted {
      $0.1 == $1.1 ? $0.0.timestamp > $1.0.timestamp : $0.1 > $1.1
    }.map(\.0)
    if terms.isEmpty { rows = try await repository.page(filter: filter, limit: 12) }
    var previous = [IndexedMessage]()
    for id in continuing.prefix(8) {
      if let cached = try await repository.message(id), !cached.isAnnoyanceHeld,
        account == nil || cached.location.account.uuidString == account
      {
        previous.append(cached)
      }
    }
    var seen = Set<String>()
    rows = (previous.prefix(4) + rows + previous.dropFirst(4)).filter {
      seen.insert($0.id).inserted
    }
    guard !rows.isEmpty else {
      state.answer = ChatAnswer(text: "No matching messages were found in the local index.")
      return
    }
    var inputs = [MessageEvidence]()
    let candidates = Array(rows.prefix(8))
    let accountIDs = Set(candidates.map { $0.location.account.uuidString })
    let settings = aiSettings(for: accountIDs)
    for r in candidates { inputs.append(try await evidence(r)) }
    let answer = await intelligence.answer(
      question: q, messages: inputs, settings: settings,
      apiKey: apiKey(for: settings), authorizeCloud: authorization(accountIDs, for: settings))
    state.answer = ChatAnswer(
      text: answer.text + "\n\nBased on \(inputs.count) locally retrieved message(s).",
      citations: answer.citations.filter { id in inputs.contains { $0.id == id } })
    try await refreshAI()
  }
}
