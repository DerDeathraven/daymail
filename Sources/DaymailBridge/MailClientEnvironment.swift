import Foundation
import MailIntelligence
import MailTransportKit

/// The app defaults to Keychain, encrypted transport and scheduled reconciliation.
/// Integration tests provide isolated credentials and drive the same actions manually.
struct MailClientEnvironment {
    var getPassword: (UUID) throws -> String = { try MailCredentials.get(for: $0) }
    var setPassword: (String, UUID) throws -> Void = { try MailCredentials.set($0, for: $1) }
    var clearPassword: (UUID) throws -> Void = { try MailCredentials.remove(for: $0) }
    var makeTransport: (TransportAccount) throws -> any MailTransport = { IMAPSMTPTransport(account: $0) }
    var appleMailAccounts: () async throws -> [AppleMailAccount] = {
        try await AppleMailTransport.discoverAccounts()
    }
    var makeAppleMailTransport: (String, String) -> any IdentityCheckedMailTransport = {
        AppleMailTransport(accountID: $0, address: $1)
    }
    var schedulesBackgroundWork = true
    var codexStatus: @Sendable () async -> CodexCLIStatus = { await CodexCLIAnalysis().status() }
    var unsubscribeBrowser: any UnsubscribeBrowsing = DaymailUnsubscribeBrowser()
    var postUnsubscribe: @Sendable (URL) async throws -> Void = { try await OneClickUnsubscribe.submit($0) }
    var archiveCapacity: @Sendable () async -> ArchiveCapacity = { await ArchiveCapacity.measure() }
}
