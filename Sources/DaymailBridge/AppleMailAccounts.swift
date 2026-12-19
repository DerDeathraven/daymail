import Foundation
import MailIntelligence
import MailStore
import MailTransportKit

extension MailClient {
  func discoverAppleMailAccounts() async throws {
    let request = UUID()
    discoveryRequest = request
    state.appleMailAccounts = []
    let choices = try await environment.appleMailAccounts()
    guard discoveryRequest == request else { return }
    state.appleMailAccounts = choices.map {
      AppleMailAccountChoice(id: $0.id, name: $0.name, addresses: $0.addresses)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func connectAppleMailAccount(id: String, address: String) async throws {
    guard let selected = state.appleMailAccounts.first(where: { $0.id == id }),
      let verifiedAddress = selected.addresses.first(where: {
        $0.caseInsensitiveCompare(address) == .orderedSame
      }) else { throw StoreError("Refresh the Apple Mail accounts and choose a sending address.") }
    guard !accounts.values.contains(where: { $0.settings.appleMailAccountID == id }),
      connectingAppleMailIDs.insert(id).inserted else {
      throw StoreError("This Apple Mail account is already connected.")
    }
    defer { connectingAppleMailIDs.remove(id) }
    var account = AccountSettings()
    account.name = selected.name.isEmpty ? verifiedAddress : selected.name
    account.address = verifiedAddress
    account.appleMailAccountID = id
    account.mode = .local
    try await storeAccount(account)
  }

  func storeAccount(_ settings: AccountSettings) async throws {
    var settings = settings
    for kind in [MailPatternKind.mailbox, .writing] {
      let text = settings[profile: kind]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard text.count <= AccountSettings.basePromptLimit else {
        throw StoreError("Each account profile can contain up to \(AccountSettings.basePromptLimit) characters.")
      }
      settings[profile: kind] = text.isEmpty ? nil : text
    }
    for prompt in [settings.summaryBasePrompt, settings.replyBasePrompt].compactMap({ $0 }) {
      guard prompt.count <= AccountSettings.basePromptLimit else {
        throw StoreError("Each base prompt can contain up to \(AccountSettings.basePromptLimit) characters.")
      }
    }
    settings.summaryBasePrompt = settings.summaryBasePrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
    settings.replyBasePrompt = settings.replyBasePrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
    if settings.summaryBasePrompt == "" { settings.summaryBasePrompt = nil }
    if settings.replyBasePrompt == "" { settings.replyBasePrompt = nil }
    let account = AccountMailbox(settings: settings, folders: accounts[settings.id]?.folders ?? [])
    if let previous = accounts[settings.id]?.settings, dotGrants[settings.id] != nil {
      if previous.address != settings.address || previous.imapHost != settings.imapHost ||
        previous.imapPort != settings.imapPort || previous.username != settings.username ||
        previous.appleMailAccountID != settings.appleMailAccountID {
        try await revokeDotAccess(accountID: settings.id)
      } else {
        dotChecks[settings.id] = nil
        if dotSession?.grant.account.uuidString == settings.id { cancelDotSession() }
      }
    }
    try await repository.put(account, bucket: "account", key: account.id)
    let summaryPromptChanged = accounts[settings.id]?.settings.summaryBasePrompt != settings.summaryBasePrompt ||
      accounts[settings.id]?.settings[profile: .mailbox] != settings[profile: .mailbox]
    if summaryPromptChanged {
      state.mailSummaryRevision &+= 1
      if state.selected?.accountID == settings.id { state.summary = "" }
    }
    if accounts[account.id]?.settings.trustedAuthService != settings.trustedAuthService {
      state.profileRevision &+= 1
    }
    accounts[account.id] = account
    transports[account.id] = nil
    idleTasks.removeValue(forKey: account.id)?.cancel()
    refreshState()
    if summaryPromptChanged, let selected = state.selected, selected.accountID == settings.id {
      try await refreshConversation(anchorID: selected.id, listRequest: listGeneration)
    }
    if environment.schedulesBackgroundWork { Task { await self.backgroundSync() } }
  }

  func appleIdentity(_ record: IndexedMessage) throws -> AppleMailMessageIdentity {
    let header = try JSONDecoder().decode(MailHeader.self, from: record.header)
    return AppleMailMessageIdentity(messageID: header.messageID, subject: record.subject,
      sender: record.sender, date: Date(timeIntervalSince1970: Double(record.timestamp)))
  }
}
