import CryptoKit
import Foundation
import MailStore

/// Only these explanations are safe to display in Settings. Storage errors can contain private paths.
public enum AssistantAccessIssue: Error, Equatable, Sendable {
  case starting, accountUnavailable, notificationsEnabled, readerUnavailable, selectionChanged, invalidAudience
  case brief(DotBriefIssue)

  public var message: String {
    switch self {
    case .starting: "Daymail is still opening the mail library. Try again once it’s ready."
    case .accountUnavailable: "This account is unavailable. Reopen Settings and choose a connected account."
    case .notificationsEnabled: "Daymail notifications are on. Leave the optional alert test off to allow read-only access."
    case .readerUnavailable: "Daymail couldn’t start the private local reader. Quit and reopen Daymail, then try again."
    case .selectionChanged: "Select an incoming message in an approved account, then try again."
    case .invalidAudience: "Enter the intended audience on one line using 1 to 254 characters."
    case .brief(.notEnrolled): "This message is outside the feed. Choose new inbox mail received after the first sync following approval."
    case .brief(.pending): "Daymail is still preparing this message. Try again after the local summary and assessment are ready."
    case .brief(.stale): "This message needs an updated local assessment or summary. Try again after Daymail refreshes it."
    case .brief(.review): "Daymail has withheld this message from sharing. Choose another eligible message."
    case .brief(.unavailable): "This message has no eligible on-device summary and assessment. Choose another message."
    case .brief(.withdrawn): "This message is no longer eligible. Choose a recent message still in the inbox."
    }
  }
}

public struct DotDraft: Identifiable, Codable, Equatable, Sendable {
  public let id, accountID, anchor, audience, text: String
}

public struct DotAccessState: Sendable {
  public internal(set) var accounts = Set<String>()
  public internal(set) var exclusive = Set<String>()
  public internal(set) var pending: DotDraft?
  public internal(set) var saved: [DotDraft] = []
  public internal(set) var listenerUnavailable = false
}

struct DotSession {
  let digest, anchor, purpose, audience: String
  let grant: DotGrant
  let event: DotEvent
  let expires: ContinuousClock.Instant
}

extension MailClient {
  private func listenForDot() throws -> String {
    if let dotListener { return dotListener.endpoint }
    guard !isAlertWorker else { throw DotError.denied }
    let listener: DotListener
    do {
      listener = try DotListener(directory: directory) { [weak self] data in
        guard let self else { return Data() }
        return await self.dotRequest(data)
      }
    } catch {
      throw AssistantAccessIssue.readerUnavailable
    }
    dotListener = listener
    dotAccess.listenerUnavailable = false
    return listener.endpoint
  }

  func restoreDotGrants() async throws {
    for grant in try await repository.dotGrants() {
      let id = grant.account.uuidString
      guard accounts[id] != nil else { try await repository.revokeDotGrant(account: grant.account); continue }
      dotGrants[id] = grant
      dotAccess.accounts.insert(id)
      if grant.exclusive { dotAccess.exclusive.insert(id) }
    }
    guard !isAlertWorker else { return }
    dotAccess.saved = try await repository.values(DotDraft.self, bucket: "dot-local-draft").filter { accounts[$0.accountID] != nil }
    if !dotGrants.isEmpty {
      do { _ = try listenForDot() } catch { dotAccess.listenerUnavailable = true }
    }
  }

  private func newDotKey() -> String {
    SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
  }

  /// Called only from foreground account approval. Never exposed as an MCP method.
  public func grantDotFeed(accountID: String, exclusive: Bool) async throws -> String {
    guard started else { throw AssistantAccessIssue.starting }
    guard !isAlertWorker, let account = UUID(uuidString: accountID), accounts[accountID] != nil else {
      throw AssistantAccessIssue.accountUnavailable
    }
    guard !exclusive || alertMode() == nil else { throw AssistantAccessIssue.notificationsEnabled }
    let endpoint = try listenForDot()
    let secret = newDotKey()
    let grant = DotGrant(account: account, digest: DotListener.digest(secret), exclusive: exclusive)
    do { try await repository.setDotGrant(grant) }
    catch {
      if dotGrants.isEmpty { dotListener = nil }
      throw error
    }
    dotGrants[accountID] = grant
    dotChecks[accountID] = nil
    dotAccess.accounts.insert(accountID)
    if exclusive { dotAccess.exclusive.insert(accountID) } else { dotAccess.exclusive.remove(accountID) }
    cancelDotSession()
    return "feed.\(endpoint).\(secret)"
  }

  public func revokeDotAccess(accountID: String) async throws {
    guard let account = UUID(uuidString: accountID), !isAlertWorker else { throw DotError.denied }
    dotGrants[accountID] = nil
    dotChecks[accountID] = nil
    if dotSession?.grant.account == account { cancelDotSession() }
    if dotGrants.isEmpty { dotListener = nil }
    try await repository.revokeDotGrant(account: account)
    dotAccess.accounts.remove(accountID)
    dotAccess.exclusive.remove(accountID)
  }

  public func cancelDotSession() {
    dotSession = nil
    dotAccess.pending = nil
  }

  /// Selection and approval happen on this Mac. The adapter cannot select a thread or recipient.
  public func grantDotSelection(anchor: String, draftAudience: String? = nil) async throws -> String {
    guard let selection = state.selected, selection.id == anchor, !selection.isConversationSent,
          let grant = dotGrants[selection.accountID] else { throw AssistantAccessIssue.selectionChanged }
    let audience = draftAudience?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard draftAudience == nil || (!audience.isEmpty && audience.count <= 254 &&
          !audience.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)) else {
      throw AssistantAccessIssue.invalidAudience
    }
    let event = try await currentDotBrief(grant, anchor: anchor, explain: true)
    guard state.selected?.id == anchor else { throw AssistantAccessIssue.selectionChanged }
    let purpose = draftAudience == nil ? "brief" : "draft"
    let secret = newDotKey()
    let endpoint = try listenForDot()
    cancelDotSession()
    let digest = DotListener.digest(secret)
    dotSession = DotSession(digest: digest, anchor: anchor, purpose: purpose, audience: audience,
                            grant: grant, event: event, expires: .now + .seconds(300))
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(300))
      if self?.dotSession?.digest == digest { self?.cancelDotSession() }
    }
    return "\(purpose).\(endpoint).\(secret).\(event.threadRef)"
  }

  private func currentDotBrief(_ grant: DotGrant, anchor: String, explain: Bool = false) async throws -> DotEvent {
    let id = grant.account.uuidString
    let revision = analysisRevision(for: id)
    let event: DotEvent
    do { event = try await repository.dotBrief(grant: grant, revision: revision, anchor: anchor) }
    catch let issue as DotBriefIssue {
      if explain { throw AssistantAccessIssue.brief(issue) }
      throw DotError.unavailable
    }
    guard accounts[id] != nil, dotGrants[id] == grant, analysisRevision(for: id) == revision else {
      throw DotError.unavailable
    }
    return event
  }

  public func approveDotDraft(_ proposal: DotDraft) async throws {
    guard let session = dotSession, session.purpose == "draft", dotAccess.pending == proposal,
          session.expires > .now, state.selected?.id == session.anchor,
          try await currentDotBrief(session.grant, anchor: session.anchor) == session.event,
          session.expires > .now, dotSession?.digest == session.digest, state.selected?.id == session.anchor
    else { throw DotError.unavailable }
    // A separate local bucket is deliberately invisible to flushDrafts and the outbox.
    cancelDotSession()
    let change = try JournalChange(put: proposal, bucket: "dot-local-draft", key: proposal.id)
    try await repository.saveDotDraft(change, grant: session.grant, anchor: session.anchor,
                                      revision: analysisRevision(for: proposal.accountID), expected: session.event)
    dotAccess.saved.append(proposal)
  }

  public func discardLocalDotDraft(_ id: String) async throws {
    guard dotAccess.saved.contains(where: { $0.id == id }) else { throw DotError.denied }
    try await repository.remove(bucket: "dot-local-draft", key: id)
    dotAccess.saved.removeAll { $0.id == id }
  }

  private func dotCoverage(_ id: String, since: Int64 = 0) -> (String, String) {
    let checks = dotChecks[id] ?? [:]
    let checked = min(checks["inbox"] ?? .distantPast, checks["sent"] ?? .distantPast)
    let full = !syncing && accounts[id] != nil && state.accountSync[id]?.issue == nil &&
      checks["inbox"] != nil && checks["sent"] != nil && checked.timeIntervalSince1970 >= Double(since) &&
      !entries.values.contains { $0.draft.accountID == id && $0.phase != .done && $0.phase != .rejected }
    let age = Date().timeIntervalSince(checked)
    let coverage = !full ? "partial" : (0...600).contains(age) ? "current" : "stale"
    return (coverage, ISO8601DateFormatter().string(from: max(checked, Date(timeIntervalSince1970: 0))))
  }

  private func dotFields(_ item: DotEvent, coverage: String) -> [String: Any] {
    let uncertain = coverage != "current" && item.reply == "none_seen"
    let rating: [String: Any] = [
      "state": item.state, "priority": item.priority as Any, "action": uncertain ? "unknown" : item.action,
      "next_step": (uncertain ? nil : item.nextStep) as Any, "deadline": (uncertain ? nil : item.deadline) as Any,
      "reply": uncertain ? "unknown" : item.reply, "native_reserved": item.reservedForNative
    ]
    return ["event_ref": item.eventRef, "arrival_ref": item.arrivalRef, "thread_ref": item.threadRef,
            "label": item.label, "summary": item.summary as Any, "rating": rating]
  }

  func dotRequest(_ data: Data) async -> Data {
    do {
      guard data.count <= 32768, let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            Set(request.keys) == ["key", "tool", "arguments"], let key = request["key"] as? String,
            key.utf8.count == 64, let tool = request["tool"] as? String,
            let args = request["arguments"] as? [String: Any], !isAlertWorker, started else { throw DotError.denied }
      let digest = DotListener.digest(key)
      let response: [String: Any]
      if tool == "daymail_list_changes" {
        guard let grant = dotGrants.values.first(where: { $0.digest == digest }) else { throw DotError.denied }
        guard Set(args.keys).isSubset(of: ["cursor","limit"]), args["cursor"] == nil || args["cursor"] is String,
              let limit = (args["limit"] ?? 10) as? Int,
              (args["limit"] as? NSNumber).map({ CFGetTypeID($0) != CFBooleanGetTypeID() }) ?? true
        else { throw DotError.invalidRequest }
        let id = grant.account.uuidString
        let revision = analysisRevision(for: id)
        let page = try await repository.dotChanges(grant: grant, revision: revision,
                                                   cursor: args["cursor"] as? String, limit: limit)
        guard accounts[id] != nil, dotGrants[id] == grant, analysisRevision(for: id) == revision else { throw DotError.denied }
        let (coverage, checked) = dotCoverage(id, since: page.changes.map(\.arrivalTime).max() ?? 0)
        let alerts = grant.exclusive && alertMode() == nil && coverage == "current"
        response = ["version": 1, "checked_at": checked, "coverage": coverage, "alert_owner": alerts,
                    "changes": page.changes.map { dotFields($0, coverage: coverage) },
                    "next_cursor": page.nextCursor, "has_more": page.hasMore]
      } else {
        guard let session = dotSession, session.digest == digest, session.expires > .now,
              args["thread_ref"] as? String == session.event.threadRef,
              try await currentDotBrief(session.grant, anchor: session.anchor) == session.event,
              dotSession?.digest == digest, session.expires > .now else { throw DotError.unavailable }
        if tool == "daymail_get_thread_brief", session.purpose == "brief", args.count == 1 {
          let (coverage, checked) = dotCoverage(session.grant.account.uuidString, since: session.event.arrivalTime)
          response = ["version": 1, "coverage": coverage, "checked_at": checked,
                      "brief": dotFields(session.event, coverage: coverage)]
        } else if tool == "daymail_propose_draft", session.purpose == "draft",
                  Set(args.keys) == ["thread_ref","text","request_id"], let text = args["text"] as? String,
                  let requestID = args["request_id"] as? String, UUID(uuidString: requestID) != nil,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 8000,
                  !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }) {
          let proposal = DotDraft(id: DotListener.digest(digest + requestID), accountID: session.grant.account.uuidString,
                                  anchor: session.anchor, audience: session.audience, text: text)
          guard dotAccess.pending == nil || dotAccess.pending == proposal else { throw DotError.denied }
          dotAccess.pending = proposal
          response = ["status": "awaiting_owner_review", "request_id": requestID]
        } else { throw DotError.denied }
      }
      return try JSONSerialization.data(withJSONObject: response)
    } catch {
      return Data("{\"error\":\"\((error as? DotError ?? .unavailable).rawValue)\"}".utf8)
    }
  }
}
