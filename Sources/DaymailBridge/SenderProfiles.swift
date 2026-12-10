import Foundation
import MailStore
import MailTransportKit

public typealias SenderProfileKind = MailStore.ProfileKind

public struct SenderProfileStatistics: Equatable, Sendable {
  public let received: Int
  public let senderScope: String
  public let firstReceived, lastReceived, updatedAt: Date
}

public struct SenderInteractionItem: Identifiable, Equatable, Sendable {
  public var id: String { sourceID }
  public let sourceID: String
  public let conversationID: String
  public let date: Date
  public let isOutgoing: Bool
  public let summary, subject: String
}

public struct SenderProfileItem: Sendable {
  public let kind: SenderProfileKind
  public let displayName, address: String
  public let detail: String?
  public let statistics: SenderProfileStatistics?
  public let history: [SenderInteractionItem]
  public let hasMore: Bool
  fileprivate let accountID: String
  fileprivate let authenticationService, authenticatedDomain: String?
}

extension MailClient {
  public nonisolated static func profileAddresses(_ fields: [String], excluding owner: String) -> [String] {
    let ownerAddress = AnnoyanceRule.senderAddress(owner)
    var seen = Set<String>()
    return mailRecipientAddresses(fields).compactMap(AnnoyanceRule.senderAddress).filter {
      $0 != ownerAddress && seen.insert($0).inserted
    }
  }

  public func authenticatedDomain(for profile: SenderProfileItem) -> String? {
    guard let service = profile.authenticationService,
          service == accounts[profile.accountID]?.settings.trustedAuthService else { return nil }
    return profile.authenticatedDomain
  }

  /// Profile reads are bounded and use only projections already written to the local store.
  public func senderProfile(accountID: String, address: String, selectedMessageID: String? = nil,
                            limit: Int = 20) async throws -> SenderProfileItem? {
    guard let repository, let account = UUID(uuidString: accountID), let settings = accounts[accountID]?.settings,
          let mailbox = AnnoyanceRule.senderAddress(address) else { return nil }
    let count = max(1, min(Int.max - 1, limit))
    guard let profile = try await repository.contactProfile(account: account, address: mailbox,
            messageID: selectedMessageID, limit: count + 1), accounts[accountID] != nil
    else { return nil }
    let person = profile.participant
    return SenderProfileItem(kind: person.kind, displayName: person.displayName, address: person.address,
      detail: person.detail.isEmpty ? nil : person.detail, statistics: profile.statistics.map {
        SenderProfileStatistics(received: $0.received, senderScope: person.organizationKey ?? person.address,
                                firstReceived: $0.firstReceived,
                                lastReceived: $0.lastReceived, updatedAt: $0.updated)
      }, history: profile.history.prefix(count).map {
        SenderInteractionItem(sourceID: $0.messageID, conversationID: $0.thread, date: $0.date, isOutgoing: $0.sent,
                              summary: $0.summary, subject: $0.subject)
      }, hasMore: profile.history.count > count, accountID: accountID,
      authenticationService: settings.trustedAuthService, authenticatedDomain: person.authenticatedDomain)
  }

  private func profileSourceRow(accountID: String, id: String) async throws -> IndexedMessage {
    guard let repository, let account = UUID(uuidString: accountID), accounts[accountID] != nil,
          let row = try await repository.message(id), row.location.account == account else {
      throw StoreError("This source message is no longer available in the local cache.")
    }
    return row
  }

  /// Profile sheets can stay open while triage revises a message outside the selected conversation.
  public func profileSourceRiskBand(accountID: String, id: String) async throws -> TriageBand? {
    item(try await profileSourceRow(accountID: accountID, id: id)).riskBand
  }

  /// Open evidence without changing the mailbox selection, draft, or provider flags.
  public func profileSource(accountID: String, id: String) async throws -> MessageItem {
    let row = try await profileSourceRow(accountID: accountID, id: id)
    guard let data = try await repository.body(id) else {
      throw StoreError("This source message is no longer available in the local cache.")
    }
    let (body, html, images) = try await Task.detached(priority: .userInitiated) {
      let source = try PropertyListDecoder().decode(RemoteMessage.self, from: data)
      return (source.text, source.htmlBody, MessageCodec.inlineImages(in: source))
    }.value
    guard accounts[accountID] != nil, try await repository.message(id)?.location == row.location else {
      throw StoreError("This source message moved. Reopen its profile to see the current copy.")
    }
    var result = item(row)
    result.body = body
    result.htmlBody = html
    result.inlineImages = images
    return result
  }
}
