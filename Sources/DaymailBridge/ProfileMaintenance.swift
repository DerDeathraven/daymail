import Foundation
import MailIntelligence
import MailStore
import MailTransportKit

extension MailClient {
  /// Inference can remain paused for hours. Header indexing and the daily snapshot have their own clock.
  func startProfileMaintenance() {
    profileTimer?.cancel()
    profileTimer = Task(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        guard self != nil else { return }
        var delay = Duration.seconds(30)
        do {
          if try await self?.maintainProfiles(limit: 48) == 48 { delay = .seconds(2) }
        } catch is CancellationError {
          return
        } catch {
          self?.diagnose("Profile maintenance", error: error)
          self?.state.status = "Profile updates paused. " + error.localizedDescription
        }
        do { try await Task.sleep(for: delay) } catch { return }
      }
    }
  }

  /// Use locally available headers and bodies only. Hydration belongs to sync and the paced summary worker.
  @discardableResult
  func maintainProfiles(limit: Int, now: Date = Date()) async throws -> Int {
    let batch = try await repository.profileIndexBatch(limit: limit)
    var changed = false
    for work in batch {
      try Task.checkCancellation()
      let row = work.message
      let account = row.location.account.uuidString
      let settings = accounts[account]?.settings
      let role = folderRole(row.location.folder, account: account)
      var participants: [ProfileParticipant] = []
      if let settings, !row.isConversationDraft, !["trash", "deleted", "spam", "junk", "outbox", "drafts"].contains(role) {
        let bytes = row.complete ? try await repository.body(row.id) : nil
        participants = await Task.detached(priority: .utility) {
          let remote = bytes.flatMap { try? PropertyListDecoder().decode(RemoteMessage.self, from: $0) }
          return Self.profileParticipants(row: row, remote: remote, settings: settings)
        }.value
        guard let current = accounts[account]?.settings, current.address == settings.address,
              current.trustedAuthService == settings.trustedAuthService else { continue }
      }
      if try await repository.finishProfileIndex(work, participants: participants) { changed = true }
    }
    let published = try await repository.refreshProfileStatistics(now: now)
    if changed || published { state.profileRevision &+= 1 }
    if changed, environment.schedulesBackgroundWork, batch.contains(where: { !$0.message.historical }) {
      Task(priority: .utility) { await self.processAnalysis(profileLimit: 2, mailSummaryLimit: 4) }
    }
    if !batch.isEmpty { diagnose("Profile indexing", "messages=\(batch.count)") }
    return batch.count
  }

  nonisolated static func profileParticipants(row: IndexedMessage, remote: RemoteMessage?,
                                               settings: AccountSettings) -> [ProfileParticipant] {
    let header = try? JSONDecoder().decode(MailHeader.self, from: row.header)
    let owner = settings.address
    if row.isConversationSent {
      let fields = (remote?.to ?? header?.to ?? []) + (remote?.cc ?? header?.cc ?? []) +
        (remote?.bcc ?? header?.bcc ?? [])
      let sender = AnnoyanceRule.senderAddress(row.sender)
      return profileAddresses(fields, excluding: owner).filter { $0 != sender }.map { address in
        let kind: ProfileKind = isCompanyMailbox(address, inReply: false) ? .company : .person
        return ProfileParticipant(address: address, displayName: profileName(address: address, fields: fields),
          kind: kind, organizationKey: organizationKey(address: address, kind: kind))
      }
    }

    let from = remote?.senderForTriage ?? row.sender
    guard let address = AnnoyanceRule.senderAddress(from), address != AnnoyanceRule.senderAddress(owner) else { return [] }
    let name = profileName(address: address, fields: [from])
    let service = settings.trustedAuthService?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let domain = service.isEmpty ? nil : remote?.authenticatedSenderDomain(trusting: [service])
    let kind = profileKind(address: address, row: row, remote: remote, header: header)
    var detail = signatureDetail(body: remote?.text ?? "", name: name)
    if kind != .person, let description = remote?.profileListDescription,
       description.caseInsensitiveCompare(name) != .orderedSame {
      detail = description
    }
    return [ProfileParticipant(address: address, displayName: name, kind: kind,
      detail: detail, organizationKey: organizationKey(address: address, kind: kind), authenticatedDomain: domain)]
  }

  // Statistics describe received From addresses. A missing receiver report must never split
  // one sender's history across counters; authentication remains a per-delivery property.
  private nonisolated static func organizationKey(address: String, kind: ProfileKind) -> String? {
    guard kind != .person, let rule = try? AnnoyanceRule.forUnsubscribe(from: address),
          rule.kind == .domain, !SenderRiskPolicy.isPublicSuffix(rule.value) else { return nil }
    return rule.value
  }

  private nonisolated static func isCompanyMailbox(_ address: String, inReply: Bool) -> Bool {
    let role = String(address.prefix { $0 != "@" && $0 != "+" })
    if ["noreply", "no-reply", "donotreply", "do-not-reply"].contains(role) { return true }
    return !inReply && ["notifications", "notification", "receipts", "billing", "orders", "newsletter",
                        "newsletters", "offers", "promotions"].contains(role)
  }

  private nonisolated static func profileKind(address: String, row: IndexedMessage,
                                               remote: RemoteMessage?, header: MailHeader?) -> ProfileKind {
    let role = String(address.prefix { $0 != "@" && $0 != "+" })
    if row.storedSmartTags.contains(.newsletter) { return .newsletter }
    let hasReply = !(remote?.references ?? header?.references ?? []).isEmpty || AuthoredMailText.isReplyOrForward(row.subject)
    let transactional = row.storedSmartTags.contains(.shopping) || row.storedSmartTags.contains(.delivery)
    if !hasReply, !transactional, remote?.hasMailingListHeaders == true,
       SmartTagPolicy.namesPublication(subject: row.subject, listDescription: remote?.profileListDescription) {
      return .newsletter
    }
    if remote?.isAutoGenerated == true || isCompanyMailbox(address, inReply: hasReply) { return .company }
    if !hasReply, row.riskBand == .safe, !row.needsRiskBackfill,
       ["support", "service", "hello", "contact", "sales", "info", "shop", "store"].contains(role) {
      if transactional { return .company }
      if let data = row.analysis, let result = (try? JSONDecoder().decode(StoredAssessment.self, from: data))?.result,
         result.risk == .ordinary, result.category == "Receipts", !result.actionNeeded { return .company }
    }
    return .person
  }

  private nonisolated static func profileName(address: String, fields: [String]) -> String {
    for field in fields where AnnoyanceRule.senderAddress(field) == address {
      if let end = field.lastIndex(of: "<") {
        let display = field[..<end].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
        if !display.isEmpty, display.count <= 120 { return display }
      }
    }
    return address
  }

  /// A short, literal signature excerpt. Require the sender's name or a signature delimiter.
  private nonisolated static func signatureDetail(body: String, name: String) -> String {
    let authored = AuthoredMailText.beforeQuotation(in: String(body.prefix(16_000)))
    let lines = authored.split(whereSeparator: \.isNewline).suffix(10).map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let firstName = name.split(separator: " ").first.map(String.init)
    let closings = ["best", "best regards", "kind regards", "regards", "thanks", "viele grüße", "mit freundlichen grüßen"]
    let marker = lines.indices.last { i in
      if lines[i] == "--" || lines[i].caseInsensitiveCompare(name) == .orderedSame { return true }
      guard i > 0, let firstName, lines[i].caseInsensitiveCompare(firstName) == .orderedSame else { return false }
      return closings.contains(lines[i - 1].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",")))
    }
    guard let marker else { return "" }
    return lines.suffix(from: marker + 1).prefix(while: { line in
      !line.isEmpty && line.count <= 100 && !line.contains("@") && !line.contains("://") &&
        !line.contains(where: \.isNumber)
    }).filter { $0.caseInsensitiveCompare(name) != .orderedSame }.prefix(2).joined(separator: " · ")
  }

  /// Runs on the same single background model consumer as triage. The store verifies that the
  /// indexed source and participant still match before accepting a result or scheduling a retry.
  func processProfileSummary(_ work: ProfileSummaryWork) async throws {
    let row = work.message
    do {
      guard accounts[row.location.account.uuidString] != nil else { return }
      let message = try await hydrate(row)
      try Task.checkCancellation()
      // Fetching a previously missing body changes its indexed evidence. The indexer will make a
      // fresh job after resolving its tags, signature and recipient metadata.
      guard row.complete else { return }
      let evidence = MessageEvidence(id: row.id, sender: message.sender, subject: message.subject,
        body: message.text, incomplete: message.bodyIssue != nil, receivedAt: message.date,
        replyAuthor: row.isConversationSent ? .owner : .correspondent)
      let summary = try await intelligence.summarizeInteraction(evidence, with: work.participant.address)
      try Task.checkCancellation()
      if try await repository.finishProfileSummary(work, summary: summary) {
        diagnose("Contact summary saved", account: row.location.account.uuidString, item: row.id)
        state.profileRevision &+= 1
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      diagnose("Contact summary", "Deferred for retry", account: row.location.account.uuidString, item: row.id, error: error)
      try await repository.deferProfileSummary(work, until: Date().addingTimeInterval(15 * 60))
    }
  }
}
