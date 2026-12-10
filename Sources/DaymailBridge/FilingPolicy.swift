import Foundation
import MailIntelligence
import MailStore

extension FilingRule {
  func matches(_ record: IndexedMessage, senderAddress: String, category: String?) -> Bool {
    guard accountID == record.location.account.uuidString,
      sender.caseInsensitiveCompare(senderAddress) == .orderedSame else { return false }
    if let exactSubject { return record.subject == exactSubject }
    guard let category else { return false }
    return self.category.isEmpty || self.category.caseInsensitiveCompare(category) == .orderedSame
  }
}

extension MailClient {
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
