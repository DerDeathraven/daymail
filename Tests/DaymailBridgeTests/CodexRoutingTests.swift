import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge
@testable import MailIntelligence

private struct UncertainMailboxAnswer: LocalInference {
    func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
        if instructions == AITask.redactionInstructions {
            return #"{"excerpts":["Please review the invoice.","Please review the invoice."],"question":"review invoice"}"#
        }
        return #"{"text":"Local invoice answer.","references":[1,2],"uncertain":true}"#
    }
}

private struct UnexpectedAPI: CloudAnalysis {
    func respond(to request: SanitizedAnalysisRequest, key: String) async throws -> CloudReply {
        Issue.record("This test never authorizes the API.")
        throw IntelligenceError.unsafe
    }
}

private actor MailboxCodex: CodexAnalysis {
    private(set) var requests = 0
    func respond(to request: SanitizedCodexRequest, beforeDispatch: @Sendable () async throws -> Void) async throws -> String {
        try await beforeDispatch()
        requests += 1
        return #"{"text":"Codex invoice answer.","references":[1,2],"uncertain":false}"#
    }
}

@MainActor @Test
func codexSelectionSurvivesRestartAndRechecksConsentAtDispatch() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    func makeClient() -> MailClient {
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.getPassword = { _ in
            Issue.record("Codex and local mail analysis must not read an API key.")
            throw MailTransportError.missingPassword
        }
        return client
    }
    let original = makeClient()
    try await original.perform(.start)
    var account = AccountSettings()
    account.mode = .codex
    try await original.storeAccount(account)
    let reopened = makeClient()
    try await reopened.perform(.start)
    #expect(reopened.accounts[account.id]?.settings.mode == .codex)
    let settings = reopened.aiSettings(for: [account.id])
    let authorize = reopened.authorization([account.id], for: settings)
    #expect(await authorize()?.mode == .codex)
    account.mode = .hybrid
    try await reopened.storeAccount(account)
    #expect(await authorize() == nil)
    #expect(reopened.aiSettings(for: [account.id]).mode == .hybrid)
    #expect(reopened.aiSettings(for: [account.id, "missing-account"]).mode == .localOnly)
    let local = try JSONDecoder().decode(DaymailBridge.AIMode.self, from: Data(#""local""#.utf8))
    let api = try JSONDecoder().decode(DaymailBridge.AIMode.self, from: Data(#""hybrid""#.utf8))
    #expect(local == .local && api == .hybrid)
    reopened.environment.codexStatus = { .authentication }
    await reopened.refreshCodexStatus()
    #expect(reopened.state.codexStatus == CodexCLIStatus.authentication.message)
}

@MainActor @Test
func mailboxQuestionsRequireEverySourceToSelectCodex() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    client.environment.getPassword = { _ in
        Issue.record("Mixed-provider and Codex-only questions must not read an API key.")
        throw MailTransportError.missingPassword
    }
    try await client.perform(.start)
    let codex = MailboxCodex()
    client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "TestAI"),
        embedded: EmbeddedModel(directory: directory), local: UncertainMailboxAnswer(), cloud: UnexpectedAPI(), codex: codex)
    var codexAccount = AccountSettings()
    codexAccount.mode = .codex
    var other = AccountSettings()
    var ids: [String] = []
    for settings in [codexAccount, other] {
        try await client.storeAccount(settings)
        let message = RemoteMessage(uid: 1, subject: "Invoice review", sender: "seller@example.net",
                                    date: .now, text: "Please review the invoice.")
        let location = MailLocation(try #require(UUID(uuidString: settings.id)), "INBOX", 1, 1)
        ids.append(try await client.cache(message, in: location, body: true, historical: true))
    }
    let question = ClientAction.ask("review invoice", accountID: nil, continuing: ids)
    for mode in [DaymailBridge.AIMode.hybrid, .local] {
        other.mode = mode
        try await client.storeAccount(other)
        try await client.perform(question)
        #expect(client.state.answer?.text.contains("Local invoice answer.") == true)
        #expect(Set(client.state.answer?.citations ?? []) == Set(ids))
        #expect(await codex.requests == 0)
        #expect(client.state.cloudPayloads.isEmpty)
    }
    other.mode = .codex
    try await client.storeAccount(other)
    try await client.perform(question)
    #expect(client.state.answer?.text.contains("Codex invoice answer.") == true)
    #expect(Set(client.state.answer?.citations ?? []) == Set(ids))
    #expect(await codex.requests == 1)
    #expect(client.state.cloudPayloads.map(\.title) == ["Codex CLI"])
    #expect(client.state.spending == 0)
}

@MainActor @Test
func provisionalCodexReviewKeepsOwnerFlagsAndDisplaysTheProviderReason() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
    try await client.perform(.start)
    var account = AccountSettings()
    account.mode = .codex
    try await client.storeAccount(account)
    let location = MailLocation(try #require(UUID(uuidString: account.id)), "INBOX", 1, 23)
    let message = RemoteMessage(uid: 23, subject: "Please review", sender: "sender@example.test", date: .now, text: "Please review the invoice.")
    let id = try await client.cache(message, in: location, body: true, historical: false)
    try await client.applyCorrection(Correction(attention: false, review: true), to: id)
    let initial = try await client.required(id)
    var local = try JSONDecoder().decode(TriageResult.self, from: Data(#"{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":true,"category":"Finance","explanation":"Review the invoice.","reviewReasons":["Needs review"],"source":"local"}"#.utf8))
    let providerReason = try #require(CodexCLIError.quota.errorDescription)
    local.reviewReasons.append(providerReason)
    local.retryWhenAvailable = true
    local.retryAfterSeconds = 900
    let review = try #require(try client.provisionalReview(initial, result: local))
    #expect(try await client.repository.deferAnalysis(initial, until: .distantFuture, provisional: review))
    let saved = try await client.required(id)
    #expect(saved.analysisPending && saved.analysisRevision == nil && saved.riskBand == nil && saved.smartTags.isEmpty)
    #expect(!saved.attention && saved.review)
    #expect(client.assessment(saved).correction?.attention == false)
    #expect(client.item(saved).explanation.contains(providerReason))
    #expect(client.item(saved).analysisSource == "local")
    #expect(try client.provisionalReview(saved, result: local) == nil)
}
