import Foundation
import MailStore
import MailTransportKit
import Testing
@testable import DaymailBridge
@testable import MailIntelligence

private actor ContextInference: LocalInference {
    private(set) var inputs: [String] = []
    let beforeAnswer: @MainActor @Sendable () async throws -> Void
    init(beforeAnswer: @escaping @MainActor @Sendable () async throws -> Void = {}) {
        self.beforeAnswer = beforeAnswer
    }
    func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
        inputs.append(input)
        try await beforeAnswer()
        return #"{"text":"A synthetic suggestion.","references":[1],"uncertain":false}"#
    }
}
private struct NoContextCloud: CloudAnalysis {
    func respond(to request: SanitizedAnalysisRequest, key: String) async throws -> CloudReply {
        Issue.record("Local account context must not reach the cloud")
        throw IntelligenceError.unsafe
    }
}

private actor ChangingContextInference: LocalInference {
    let change: @MainActor @Sendable () async throws -> Void
    private(set) var inputs: [String] = []
    init(change: @escaping @MainActor @Sendable () async throws -> Void) { self.change = change }
    func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
        inputs.append(input)
        if inputs.count == 1 { try await change() }
        return #"{"risk":"ordinary","importance":"normal","actionNeeded":true,"category":"Work","explanation":"The creator requests help with a PDF upload.","uncertain":false}"#
    }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["MAIL_CONTEXT_MODEL_CACHE"] != nil))
func triageDiscardsOldContextAndRetainsOwnerCorrectionsUntilReplacement() async throws {
    let cache = try #require(ProcessInfo.processInfo.environment["MAIL_CONTEXT_MODEL_CACHE"])
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
    client.environment.archiveCapacity = { .available }
    try await client.perform(.start)
    var account = AccountSettings()
    account.mode = .local
    account.summaryBasePrompt = "Digital instructions marketplace"
    account.replyBasePrompt = "PDF upload support"
    try await client.storeAccount(account)
    let originalAccount = account
    let local = ChangingContextInference {
        var changed = originalAccount
        changed.replyBasePrompt = "Updated PDF upload support"
        try await client.storeAccount(changed)
    }
    let runtime = EmbeddedModel(directory: URL(fileURLWithPath: cache))
    client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "TestAI"),
        embedded: runtime, local: local, cloud: NoContextCloud())
    let remote = RemoteMessage(uid: 1, subject: "PDF upload", sender: "creator@example.net",
                               date: .now, text: "Could you raise the PDF upload limit?")
    let id = try await client.cache(remote, in: MailLocation(UUID(uuidString: account.id)!, "INBOX", 1, 1), body: true, historical: true)
    let old = Data(#"{"result":{"version":1,"risk":"suspicious","importance":"normal","actionNeeded":true,"category":"Work","explanation":"Old assessment","reviewReasons":[],"source":"local"},"correction":{"attention":true,"review":true}}"#.utf8)
    try await client.repository.analyze(id, result: old, attention: true, review: true, riskBand: .suspicious,
                                       smartTags: [], revision: "old-policy")
    await client.processAnalysis(archiveLimit: 1)
    let rejected = try await client.required(id)
    #expect(rejected.analysis == old && rejected.analysisRevision == "old-policy")
    await client.processAnalysis(archiveLimit: 1)
    let replaced = try await client.required(id)
    #expect(replaced.analysisRevision == client.analysisRevision(for: account.id))
    #expect(client.assessment(replaced).result?.risk == .ordinary)
    #expect(client.assessment(replaced).correction?.review == true)
    let inputs = await local.inputs
    #expect(inputs.count == 2)
    #expect(inputs[0].contains("Digital instructions marketplace") && inputs[0].contains("PDF upload support"))
    #expect(inputs[1].contains("Updated PDF upload support"))
}

@MainActor @Test
func accountContextSurvivesRestartClearsAndDecodesLegacySettings() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    func client() -> MailClient {
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
        return client
    }
    let first = client()
    try await first.perform(.start)
    var work = AccountSettings()
    work.name = "Synthetic work"
    work.address = "work@example.org"
    work.appleMailAccountID = "synthetic-work"
    work.summaryBasePrompt = "Project background for summaries."
    work.replyBasePrompt = "Reply in a concise, friendly tone."
    try await first.storeAccount(work)
    var legacy = AccountSettings()
    legacy.name = "Legacy"
    legacy.address = "legacy@example.org"
    let legacyBytes = try JSONEncoder().encode(legacy)
    #expect(!String(decoding: legacyBytes, as: UTF8.self).contains("BasePrompt"))
    let decoded = try JSONDecoder().decode(AccountSettings.self, from: legacyBytes)
    #expect(decoded.summaryBasePrompt == nil && decoded.replyBasePrompt == nil)
    try await first.storeAccount(decoded)

    let reopened = client()
    try await reopened.perform(.start)
    #expect(reopened.accounts[work.id]?.settings == work)
    #expect(reopened.accounts[legacy.id]?.settings == legacy)
    work.summaryBasePrompt = "  \n "
    work.replyBasePrompt = nil
    try await reopened.perform(.saveAccount(work, password: ""))
    let cleared = client()
    try await cleared.perform(.start)
    #expect(cleared.accounts[work.id]?.settings.summaryBasePrompt == nil)
    #expect(cleared.accounts[work.id]?.settings.replyBasePrompt == nil)
    work.replyBasePrompt = String(repeating: "a", count: AccountSettings.basePromptLimit + 1)
    await #expect(throws: StoreError.self) { try await cleared.perform(.saveAccount(work, password: "")) }
    #expect(cleared.accounts[work.id]?.settings.replyBasePrompt == nil)
}

@MainActor @Test
func replyUsesCachedHistoryInOrderAndKeepsTheSelectedTargetLast() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
    client.environment.makeTransport = { _ in throw MailTransportError.missingPassword }
    try await client.perform(.start)
    let local = ContextInference()
    client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "TestAI"),
        embedded: EmbeddedModel(directory: directory), local: local, cloud: NoContextCloud())
    var account = AccountSettings()
    account.address = "owner@example.org"
    account.mode = .local
    account.sentFolder = "Gesendet"
    try await client.storeAccount(account)
    let uuid = try #require(UUID(uuidString: account.id))
    var ids = [String]()
    for turn in 1...10 {
        let sent = turn == 3
        let message = RemoteMessage(uid: UInt32(turn), subject: "Schedule",
            sender: sent ? "old-alias@example.org" : account.address,
            date: Date(timeIntervalSince1970: Double(turn)), messageID: "<turn-\(turn)@example.org>",
            references: turn == 1 ? [] : ["<turn-1@example.org>"], text: "Synthetic body \(turn)")
        let location = MailLocation(uuid, sent ? "Gesendet" : "INBOX", 1, UInt32(turn))
        ids.append(try await client.cache(message, in: location, body: turn != 2, historical: true))
    }

    // The transport is offline. Missing earlier bodies are optional, but the target itself is required.
    let suggestion = try await client.suggestReply(to: ids[8], accountID: account.id, draftBody: "", turns: [], instruction: "")
    #expect(suggestion.notices.contains(where: { $0.contains("earlier messages") }))
    let input = try #require(await local.inputs.last)
    let json = try #require(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
    let messages = try #require(json["messages"] as? [[String: Any]])
    #expect(messages.compactMap { $0["body"] as? String } == (3...9).map { "Synthetic body \($0)" })
    #expect(messages.compactMap { $0["replyAuthor"] as? String } == ["owner"] + Array(repeating: "correspondent", count: 6))
    #expect(messages.compactMap { $0["isReplyTarget"] as? Bool } == Array(repeating: false, count: 6) + [true])

    await #expect(throws: MailTransportError.self) {
        try await client.suggestReply(to: ids[1], accountID: account.id)
    }
    #expect(await local.inputs.count == 1)
}

@MainActor @Test
func summaryAndReplyUseOnlyTheSelectedAccountsMatchingPrompt() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
    try await client.perform(.start)
    let local = ContextInference()
    client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "TestAI"),
        embedded: EmbeddedModel(directory: directory), local: local, cloud: NoContextCloud())
    var ids: [String] = []
    var accounts: [AccountSettings] = []
    for name in ["work", "personal"] {
        var account = AccountSettings()
        account.name = name
        account.address = name + "@example.org"
        account.mode = .local
        account.summaryBasePrompt = name + " summary background"
        account.replyBasePrompt = name + " reply background"
        try await client.storeAccount(account)
        accounts.append(account)
        let message = RemoteMessage(uid: 1, subject: "Synthetic question", sender: "sender@example.net",
            date: .now, text: "Can we discuss the project tomorrow?")
        ids.append(try await client.cache(message, in: MailLocation(UUID(uuidString: account.id)!, "INBOX", 1, 1), body: true, historical: true))
    }
    for index in 0..<2 {
        try await client.summarize(ids[index])
        let suggestion = try await client.suggestReply(to: ids[index], accountID: accounts[index].id)
        #expect(suggestion == "A synthetic suggestion.")
    }
    await #expect(throws: StoreError.self) {
        _ = try await client.suggestReply(to: ids[0], accountID: accounts[1].id)
    }
    let inputs = await local.inputs
    #expect(inputs.count == 4)
    for (index, expected) in ["work summary background", "work reply background", "personal summary background", "personal reply background"].enumerated() {
        let json = try #require(JSONSerialization.jsonObject(with: Data(inputs[index].utf8)) as? [String: Any])
        #expect(json["ownerContext"] as? String == expected)
    }
    let refinement = try await client.suggestReply(to: ids[0], accountID: accounts[0].id,
        draftBody: "My handwritten opening.", turns: [.init(instruction: "", body: "A synthetic suggestion.")],
        instruction: "Make the reply more formal.")
    #expect(refinement.body == "A synthetic suggestion." && refinement.notices.isEmpty)
    let observed = await local.inputs
    let latest = try #require(observed.last)
    let fields = try #require(JSONSerialization.jsonObject(with: Data(latest.utf8)) as? [String: Any])
    #expect(fields["ownerContext"] as? String == "work reply background")
    let replyContext = try #require(fields["replyContext"] as? [String: Any])
    #expect(replyContext["draftBody"] as? String == "My handwritten opening.")
    #expect(replyContext["instruction"] as? String == "Make the reply more formal.")
    #expect(latest.contains("A synthetic suggestion."))
    #expect(client.state.drafts.isEmpty && client.entries.isEmpty)
    #expect(client.state.cloudPayloads.isEmpty)

    let workAccount = accounts[0]
    let changing = ContextInference {
        var changed = workAccount
        changed.replyBasePrompt = "Updated synthetic preferences"
        try await client.storeAccount(changed)
    }
    client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "ChangingAI"),
        embedded: EmbeddedModel(directory: directory), local: changing, cloud: NoContextCloud())
    await #expect(throws: StoreError.self) {
        _ = try await client.suggestReply(to: ids[0], accountID: workAccount.id, draftBody: "",
            turns: [.init(instruction: "", body: refinement.body)], instruction: "Ask about tomorrow.")
    }
}

@MainActor @Test
func changedContextRequeuesOnlyItsAccountAndClearingSurvivesRestart() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = MailClient(directory: directory)
    client.environment.schedulesBackgroundWork = false
    client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
    try await client.perform(.start)
    var settings: [AccountSettings] = []
    var ids: [String] = []
    let old = Data(#"{"result":{"risk":"ordinary","source":"local","processingComplete":true},"correction":{"attention":true,"review":true}}"#.utf8)
    for index in 0..<2 {
        var account = AccountSettings()
        account.summaryBasePrompt = "project \(index)"
        account.replyBasePrompt = "customer support"
        try await client.storeAccount(account)
        settings.append(account)
        let remote = RemoteMessage(uid: 1, subject: "Synthetic upload question", sender: "creator@example.net",
                                   date: .now, text: "Could you raise the PDF upload limit?")
        let id = try await client.cache(remote, in: MailLocation(UUID(uuidString: account.id)!, "INBOX", 1, 1), body: true, historical: true)
        ids.append(id)
        try await client.repository.analyze(id, result: old, attention: true, review: true, riskBand: nil,
                                           smartTags: [], revision: client.analysisRevision(for: account.id))
    }
    #expect(try await client.accountArchiveCandidates(limit: 10, cachedOnly: true).isEmpty)
    let oldRevision = client.analysisRevision(for: settings[0].id)
    settings[0].replyBasePrompt = "Upload support for digital instructions"
    try await client.storeAccount(settings[0])
    let candidates = try await client.accountArchiveCandidates(limit: 10, cachedOnly: true)
    #expect(candidates.map(\.id) == [ids[0]])
    #expect(candidates.first?.analysis == old && candidates.first?.analysisRevision == oldRevision)
    let replacement = try #require(candidates.first)
    #expect(try await client.repository.finishArchiveAnalysis(replacement, result: old, attention: true,
       review: true, riskBand: nil, smartTags: [], revision: client.analysisRevision(for: settings[0].id)))
    #expect(try await client.accountArchiveCandidates(limit: 10, cachedOnly: true).isEmpty)
    settings[0].summaryBasePrompt = nil
    settings[0].replyBasePrompt = nil
    try await client.storeAccount(settings[0])
    let reopened = MailClient(directory: directory)
    reopened.environment.schedulesBackgroundWork = false
    reopened.environment.getPassword = { _ in throw MailTransportError.missingPassword }
    try await reopened.perform(.start)
    #expect(reopened.analysisRevision(for: settings[0].id) == AnalysisPromptVersion.current)
    #expect(try await reopened.accountArchiveCandidates(limit: 10, cachedOnly: true).map(\.id) == [ids[0]])
    #expect(try await reopened.repository.message(ids[0])?.analysis == old)
}
