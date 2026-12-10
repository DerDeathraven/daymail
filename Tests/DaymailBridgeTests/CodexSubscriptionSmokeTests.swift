import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge

/// Opt in explicitly because this test uses the Mac's installed model and two Codex turns.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["DAYMAIL_LIVE_CODEX_REPLY"] == "1"))
func signedInCodexWritesAnAnonymizedReply() async throws {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appending(path: "DaymailCodex-" + UUID().uuidString)
    let intelligenceDirectory = directory.appending(path: "Intelligence")
    try manager.createDirectory(at: intelligenceDirectory, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: directory) }
    let installed = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Daymail/Intelligence/Models")
    try manager.createSymbolicLink(at: intelligenceDirectory.appending(path: "Models"),
                                   withDestinationURL: installed)

    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
    try await client.perform(.start)
    var account = AccountSettings()
    account.name = "Synthetic reply smoke"
    account.address = "owner@daymail-fixture.invalid"
    account.mode = .codex
    try await client.storeAccount(account)
    let remote = RemoteMessage(uid: 1, subject: "Project review",
        sender: "Quin Zorven <quin@daymail-fixture.invalid>", date: .now,
        text: "Can you review the project tomorrow? My ticket is QX-81942. Thank you, Quin Zorven.")
    let id = try await client.cache(remote, in: MailLocation(try #require(UUID(uuidString: account.id)),
        "INBOX", 1, 1), body: true, historical: true)
    let suggestion = try await client.suggestReply(to: id, accountID: account.id)
    #expect(!suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    account.replyBasePrompt = "Use a friendly tone. The private project name is VELNOCANARY."
    try await client.storeAccount(account)
    let revision = try await client.suggestReply(to: id, accountID: account.id,
        draftBody: "I can review the project tomorrow. My ticket is QX-81942.",
        turns: [.init(instruction: "", body: suggestion)],
        instruction: "Make the reply shorter and mention tomorrow.")
    #expect(!revision.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    let receipts = try await client.intelligence.cloudHistory()
    #expect(receipts.count == 2)
    for receipt in receipts {
        #expect(receipt.provider == .codex)
        for privateValue in ["Quin", "Zorven", "daymail-fixture.invalid", "QX-81942", "VELNOCANARY", id, account.id] {
            #expect(!receipt.payload.localizedCaseInsensitiveContains(privateValue))
        }
    }
    #expect(await client.intelligence.monthlySpendUSD() == 0)
}
