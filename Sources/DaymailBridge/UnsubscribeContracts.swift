import Foundation
import CryptoKit
import MailIntelligence
import MailStore
import MailTransportKit

/// Request delivery and provider confirmation are separate milestones.
public enum UnsubscribePhase: String, Codable, Sendable {
  case queued, working, requested, confirmed, needsUser, failed
}

public struct UnsubscribeJob: Identifiable, Codable, Equatable, Sendable {
  public let id: String
  public let accountID: String
  public let messageID: String
  public let sender: String
  public let ruleValue: String
  public let ruleKind: AnnoyanceRule.Kind
  public let createdAt: Date
  public var phase: UnsubscribePhase = .queued
  public var detail = ""
  public var handoffURL: URL?
  public var listID: String?
  public var routeKey: String?
  public var outboxID: String?
  public var confirmationMessageID: String?
  public var recipient = ""
  public var confirmedAllMarketing = false
  public var confirmationLinkUsed = false
  public var awaitingPublisher = false
  public var emailRejected = false

  public static func companyRule(from sender: String) throws -> AnnoyanceRule {
    let rule = try AnnoyanceRule.forUnsubscribe(from: sender)
    if rule.kind == .domain, SenderRiskPolicy.isPublicSuffix(rule.value) {
      return try AnnoyanceRule(kind: .sender, value: sender)
    }
    return rule
  }

  public func matches(_ message: MessageItem) -> Bool {
    guard accountID == message.accountID else { return false }
    if messageID == message.id { return true }
    let sameList = listID != nil && message.unsubscribeListID?.caseInsensitiveCompare(listID ?? "") == .orderedSame
    let sameRoute = listID == nil && message.unsubscribeListID == nil && routeKey != nil && routeKey == message.unsubscribeRouteKey
    guard sameList || sameRoute,
          let original = AnnoyanceRule.senderAddress(sender) else { return false }
    let raw = message.sender.contains("@") || message.sender.contains("<") || message.sender.contains(">")
      ? message.sender : message.senderAddress
    return AnnoyanceRule.senderAddress(raw) == original
  }

  public init(id: String = UUID().uuidString, accountID: String, messageID: String,
              sender: String, rule: AnnoyanceRule, listID: String? = nil, createdAt: Date = .now) {
    self.id = id
    self.accountID = accountID
    self.messageID = messageID
    self.sender = sender
    self.ruleKind = rule.kind
    self.ruleValue = rule.value
    self.createdAt = createdAt
    self.listID = listID
  }
}

extension UnsubscribeOptions {
  /// Older lists may use a stable unsubscribe mailbox or personalized URL in place of List-ID.
  var routeKey: String? {
    guard listID == nil else { return nil }
    let parts: [String]
    if let mail { parts = ["mail", mail.address.lowercased(), mail.subject, mail.body] }
    else if let webURL { parts = ["web", webURL.absoluteString] }
    else { return nil }
    let bytes = Data(parts.joined(separator: "\u{0}").utf8)
    return Data(SHA256.hash(data: bytes)).base64EncodedString()
  }
}
