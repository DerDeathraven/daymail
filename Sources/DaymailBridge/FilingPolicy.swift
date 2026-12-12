import Foundation
import MailIntelligence
import MailStore

extension FilingRule {
  func matches(_ record: IndexedMessage, senderAddress: String, category: String?) -> Bool {
    matches(account: record.location.account.uuidString, senderAddress: senderAddress, subject: record.subject, category: category)
  }

  func matches(account: String, senderAddress: String, subject: String, category: String?) -> Bool {
    guard accountID == account,
      sender.caseInsensitiveCompare(senderAddress) == .orderedSame else { return false }
    if let exactSubject { return subject == exactSubject }
    guard let category else { return false }
    return self.category.isEmpty || self.category.caseInsensitiveCompare(category) == .orderedSame
  }
}

extension MailClient {
  public func filingFolders(for account: String) -> [String] {
    (accounts[account]?.folders ?? []).filter { !unsafeDestination($0, account: account) }
  }

  public func filingStatus(for rule: FilingRule) -> String {
    guard rule.enabled else { return "Unapproved" }
    guard rule.exactSubject != nil || FilingValidation.approvedLocalCategories.contains(rule.category) else {
      return "Suggests a folder"
    }
    guard accounts[rule.accountID]?.settings.automation == true else { return "Automatic filing off" }
    guard passesFeedbackGate(rule.accountID) else { return "Paused after feedback" }
    guard filingFolders(for: rule.accountID).contains(rule.destination) else { return "Choose a filing folder" }
    return "Automatic for eligible mail"
  }

  func folderForCategory(_ category: String, account: String) -> String {
    accounts[account]?.folders.first { $0.caseInsensitiveCompare(category) == .orderedSame } ?? category
  }

  public func filingSuggestions(account: String?) async throws -> [FilingSuggestion] {
    if !started { try await start() }
    let rows = try await repository.filingCandidates(account: account)
    var positions = [FilingSuggestion.ID: Int]()
    var suggestions = [FilingSuggestion]()
    for row in rows {
      try Task.checkCancellation()
      guard accounts[row.account] != nil, let sender = MailAnnoyanceRule.senderAddress(row.sender),
        !state.rules.contains(where: {
          $0.matches(account: row.account, senderAddress: sender, subject: row.subject, category: row.category)
        }) else { continue }
      let destination = folderForCategory(row.category, account: row.account)
      let id = FilingSuggestion.ID(account: row.account, sender: sender, subject: row.subject, destination: destination)
      if let index = positions[id] {
        suggestions[index].count += row.count
      } else {
        positions[id] = suggestions.count
        suggestions.append(FilingSuggestion(id: id, exampleID: row.exampleID, count: row.count))
      }
    }
    return suggestions
  }

  private func canApplyRules(_ record: IndexedMessage) -> Bool {
    let account = record.location.account.uuidString
    return accounts[account]?.settings.automation == true && passesFeedbackGate(account)
      && !record.historical && !record.flagged && !record.isAnnoyanceListed
      && record.location.folder.caseInsensitiveCompare("INBOX") == .orderedSame
      && assessment(record).correction == nil
  }

  func explicitRule(for record: IndexedMessage) -> FilingRule? {
    guard canApplyRules(record) else { return nil }
    let sender = Self.address(record.sender)
    let rules = state.rules.filter {
      $0.enabled && $0.matches(record, senderAddress: sender, category: nil)
    }
    guard rules.count == 1, let rule = rules.first,
      accounts[rule.accountID]?.folders.contains(rule.destination) == true,
      !unsafeDestination(rule.destination, account: rule.accountID) else { return nil }
    return rule
  }

  /// Category rules rely on the evaluated model. An exact filter supplies its own
  /// destination, and must still match the rule snapshot taken before inference.
  func automaticRule(for record: IndexedMessage, assessment stored: StoredAssessment) -> FilingRule? {
    guard canApplyRules(record), stored.correction == nil, let result = stored.result,
      result.source == .local, result.risk == .ordinary,
      result.importance == .normal || result.importance == .low,
      !result.actionNeeded, result.reviewReasons.isEmpty, result.processingComplete == true
    else { return nil }
    let category = FilingValidation.approvedLocalCategories.contains(result.category)
      ? result.category : nil
    let sender = Self.address(record.sender)
    let rules = state.rules.filter {
      $0.enabled && $0.matches(record, senderAddress: sender, category: category)
    }
    guard rules.count == 1, let rule = rules.first,
      accounts[rule.accountID]?.folders.contains(rule.destination) == true,
      !unsafeDestination(rule.destination, account: rule.accountID) else { return nil }
    if rule.exactSubject != nil || stored.ownerRule != nil {
      guard rule == stored.ownerRule else { return nil }
    }
    return rule
  }
}
