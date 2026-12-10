import Foundation
import MailStore
import Testing
@testable import DaymailBridge

@MainActor
private func startWelcomeFixture(_ directory: URL) async throws -> MailClient {
    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    try await client.perform(.start)
    return client
}

@MainActor @Test func welcomeRemainsAvailableUntilDismissedAndStaysClosedOnRelaunch() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fresh = try await startWelcomeFixture(directory)
    #expect(fresh.state.shouldShowWelcome)
    var account = AccountSettings()
    account.appleMailAccountID = "synthetic-apple-account"
    account.address = "owner@example.invalid"
    try await fresh.storeAccount(account)
    let resumed = try await startWelcomeFixture(directory)
    #expect(resumed.state.shouldShowWelcome)
    try await resumed.perform(.dismissWelcome)
    #expect(!resumed.state.shouldShowWelcome)
    let reopened = try await startWelcomeFixture(directory)
    #expect(!reopened.state.shouldShowWelcome)
    #expect(reopened.state.accounts.map(\.id) == [account.id])
}

@MainActor @Test func configuredPreWelcomeInstallKeepsItsWorkspaceEvenAfterLastAccountRemoval() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let legacy = try MessageStore(file: directory.appending(path: "Mail.sqlite"))
    var account = AccountSettings()
    account.appleMailAccountID = "legacy-synthetic-account"
    account.address = "owner@example.invalid"
    try await legacy.put(AccountMailbox(settings: account), bucket: "account", key: account.id)
    let upgraded = try await startWelcomeFixture(directory)
    #expect(!upgraded.state.shouldShowWelcome)
    try await upgraded.perform(.removeAccount(account.id))
    let empty = try await startWelcomeFixture(directory)
    #expect(empty.state.accounts.isEmpty)
    #expect(!empty.state.shouldShowWelcome)
}
