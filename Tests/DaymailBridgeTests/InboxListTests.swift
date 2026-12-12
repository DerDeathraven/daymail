import Combine
import Foundation
import MailStore
import Testing
@testable import DaymailBridge
@testable import MailTransportKit

@MainActor @Test
func inboxSuggestionsGroupAcrossPagesAndRespectSavedRulesAndAccountApproval() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  try await client.perform(.start)
  var personal = AccountSettings(), studio = AccountSettings()
  personal.name = "Personal"
  studio.name = "Studio"
  client.accounts[personal.id] = AccountMailbox(settings: personal, folders: ["INBOX", "Receipts"])
  client.accounts[studio.id] = AccountMailbox(settings: studio, folders: ["INBOX", "Archive"])
  client.refreshState()
  let result = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Receipts","explanation":"Receipt.","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
  func insert(_ uid: UInt32, _ account: AccountSettings, sender: String) async throws -> String {
    let uuid = try #require(UUID(uuidString: account.id))
    let mail = RemoteMessage(uid: uid, subject: "Monthly receipt", sender: sender,
                             date: .now.addingTimeInterval(-Double(300 - uid)), text: "Synthetic receipt.")
    let id = try await client.cache(mail, in: MailLocation(uuid, "INBOX", 1, uid), body: true, historical: true)
    try await client.repository.analyze(id, result: result, attention: false, review: false, riskBand: .safe)
    return id
  }
  let first = try await insert(1, personal, sender: "Billing <receipts@example.org>")
  let newest = try await insert(2, personal, sender: "Example <RECEIPTS@example.org>")
  _ = try await insert(3, studio, sender: "receipts@example.org")
  try await client.perform(.list(.accountInbox(accountID: studio.id), query: "unrelated", more: false))
  #expect(client.state.messages.isEmpty)
  let proposals = try await client.filingSuggestions(account: nil)
  #expect(proposals.count == 2)
  let grouped = try #require(proposals.first { $0.id.account == personal.id })
  #expect(grouped.count == 2 && grouped.exampleID == newest)
  let missing = try #require(proposals.first { $0.id.account == studio.id })
  #expect(missing.draft(availableFolders: client.filingFolders(for: studio.id)).destination.isEmpty)
  var rule = grouped.draft(availableFolders: client.filingFolders(for: personal.id))
  #expect(rule.exactSubject == "Monthly receipt" && rule.destination == "Receipts" && !rule.enabled)
  try await client.perform(.saveRule(rule))
  #expect(try await client.filingSuggestions(account: personal.id).isEmpty)
  #expect(try await client.filingSuggestions(account: studio.id).count == 1)
  #expect(client.filingStatus(for: rule) == "Unapproved")
  rule.enabled = true
  try await client.perform(.saveRule(rule))
  #expect(client.filingStatus(for: rule) == "Automatic filing off")
  personal.automation = true
  try await client.storeAccount(personal)
  #expect(client.filingStatus(for: rule) == "Automatic for eligible mail")
  rule.exactSubject = nil
  rule.category = "Receipts"
  try await client.perform(.saveRule(rule))
  #expect(client.filingStatus(for: rule) == "Suggests a folder")
  #expect(try await client.filingSuggestions(account: personal.id).isEmpty)
  #expect(try await client.required(first).location.folder == "INBOX")
  try await client.perform(.removeRule(rule.id))
  #expect(try await client.filingSuggestions(account: personal.id).first?.count == 2)
}

private actor SearchMailbox {
  var searches = [String]()
  var headerRequests = [[UInt32]]()

  func execute(_ request: AppleMailRequest) throws -> Data {
    func reply(_ value: Any) throws -> Data {
      try JSONSerialization.data(withJSONObject: ["ok": true, "value": value])
    }
    switch request.op {
    case "inventory": return try reply([])
    case "search":
      searches.append((request.accountID ?? "") + "/" + (request.folder ?? ""))
      return try reply(Array(1...210))
    case "fetch":
      #expect(request.body == false)
      let ids = request.uids ?? []
      headerRequests.append(ids)
      return try reply(ids.map { uid -> [String: Any] in
        ["uid": uid, "subject": "Header \(uid)", "sender": "staff@example.org", "timestamp": 10_000 + Int(uid),
         "read": false, "flagged": false]
      })
    default: throw AppleMailAutomationError.unsupported
    }
  }
}

@MainActor @Test
func connectedBodyMatchesKeepTheirMailboxRiskAndOrderAcrossPages() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let provider = SearchMailbox()
  let client = MailClient(directory: directory)
  client.environment = FixtureCredentials().environment()
  client.environment.makeAppleMailTransport = { id, address in
    AppleMailTransport(accountID: id, address: address) { request in try await provider.execute(request) }
  }
  try await client.perform(.start)
  var work = AccountSettings()
  work.appleMailAccountID = "Work"
  work.address = "owner@example.org"
  let uuid = try #require(UUID(uuidString: work.id))
  client.accounts[work.id] = AccountMailbox(settings: work, folders: ["INBOX", "Archive"])
  let inventory = try await client.transport(work.id).inventory(folder: "INBOX")
  let scope = MailScope.accountInbox(accountID: work.id)
  func seed(_ uid: UInt32, account: UUID, subject: String, band: RiskBand) async throws -> String {
    let m = RemoteMessage(uid: uid, subject: subject, sender: "Billing <updates@notice.example>",
                          date: Date(timeIntervalSince1970: Double(uid)), text: "Synthetic body.")
    let id = try await client.cache(m, in: MailLocation(account, "INBOX", inventory.uidValidity, uid),
                                    body: true, historical: true)
    try await client.repository.analyze(id, result: Data("{}".utf8), attention: true,
                                        review: band != .safe, riskBand: band)
    return id
  }
  // The provider-only matches are outside a descending page of 100 UIDs.
  let important = try await seed(1, account: uuid, subject: "Approval", band: .safe)
  let scam = try await seed(2, account: uuid, subject: "Urgent payment", band: .scam)
  _ = try await seed(3, account: UUID(), subject: "caseword", band: .safe)
  try await client.perform(.list(scope, query: "caseword", more: false, risk: .scam, sort: .newest))
  #expect(client.state.messages.isEmpty)
  try await client.perform(.searchServer)
  #expect(client.state.messages.map(\.id) == [scam])
  #expect(!client.state.hasMore && client.state.connectedSearchNote != nil)
  #expect(await provider.headerRequests.map(\.count) == [100])

  try await client.perform(.list(scope, query: "caseword", more: false, sort: .oldest))
  #expect(Array(client.state.messages.prefix(2).map(\.id)) == [important, scam])
  try await client.perform(.list(scope, query: "caseword", more: false, sort: .importantFirst))
  #expect(client.state.messages.first?.id == important && client.state.messages.first?.isPriorityForList == true)
  var pageUpdates = 0
  let observation = client.objectWillChange.sink { pageUpdates += 1 }
  try await client.list() // Ordinary sync/analysis refresh preserves active body-only hits.
  #expect(pageUpdates == 0)
  #expect(client.state.messages.first?.id == important && client.state.hasMore)
  try await client.perform(.list(scope, query: "caseword", more: true, sort: .importantFirst))
  observation.cancel()
  #expect(pageUpdates == 1)
  #expect(client.state.messages.count == 200)
  #expect(client.state.messages.allSatisfy { $0.accountID == work.id })
  #expect(await provider.searches == ["Work/INBOX"])
  #expect(await provider.headerRequests.map(\.count) == [100, 100])
  // Provider body hits and newly imported headers obey the same local hold.
  try await client.perform(.addAnnoyanceRule(.sender, "staff@example.org"))
  #expect(Set(client.state.messages.map(\.id)) == [important, scam])
  let rule = try #require(client.state.annoyanceRules.first)
  try await client.perform(.removeAnnoyanceRule(rule.id))
  #expect(client.state.messages.count == 200)

  // An unrelated query or account cannot inherit connected search results.
  try await client.perform(.list(scope, query: "somethingelse", more: false))
  #expect(client.state.messages.isEmpty && client.state.connectedSearchNote == nil)
  try await client.perform(.searchServer)
  #expect(!client.state.messages.isEmpty)
  #expect(client.state.connectedSearchNote == "Searched local mail and 1 server mailbox.")
  try await client.perform(.removeAccount(work.id))
  #expect(client.serverMatches.isEmpty && client.state.messages.isEmpty && !client.state.hasMore)
}

@MainActor @Test
func annoyanceListSeparatesArrivalsAndKeepsImportantMailFromTheSameSender() async throws {
  let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  func makeClient() -> MailClient {
    let c = MailClient(directory: directory)
    c.environment = FixtureCredentials().environment()
    return c
  }
  let client = makeClient()
  try await client.perform(.start)
  let account = UUID(), sender = "Studio <updates@news.studio.example>"
  var settings = AccountSettings()
  settings.id = account.uuidString
  settings.automation = true
  client.accounts[settings.id] = AccountMailbox(settings: settings, folders: ["INBOX", "Reading"])
  var filing = FilingRule()
  filing.accountID = settings.id
  filing.sender = "updates@news.studio.example"
  filing.exactSubject = "Studio news"
  filing.destination = "Reading"
  filing.enabled = true
  try await client.perform(.saveRule(filing))
  func arrival(_ uid: UInt32, _ subject: String) async throws -> String {
    var m = RemoteMessage(uid: uid, subject: subject, sender: sender,
      date: Date(timeIntervalSince1970: Double(uid)), text: "Synthetic body.")
    m.references = ["<thread@studio.example>"]
    return try await client.cache(m, in: MailLocation(account, "INBOX", 5, uid), body: true, historical: false)
  }
  let promo = try await arrival(1, "Studio news")
  let prior = try await client.required(promo)
  #expect(client.explicitRule(for: prior) == filing)
  try await client.perform(.list(.inbox, query: "", more: false))
  try await client.perform(.open(promo))
  try await client.perform(.addAnnoyanceRule(.domain, "studio.example"))
  let annoyance = try #require(client.state.annoyanceRules.first)
  #expect(client.state.messages.isEmpty && client.state.selected == nil)
  #expect(try await client.currentMessageForNotification(prior.id) == nil)
  let held = try await client.required(promo)
  #expect(client.explicitRule(for: held) == nil)
  let due = try await arrival(2, "Your appointment changed")
  try await client.perform(.list(.attention, query: "", more: false))
  #expect(client.state.messages.isEmpty)
  try await client.perform(.list(.annoyance, query: "", more: false))
  #expect(client.state.messages.map(\.id) == [due] && client.state.messages.first?.conversationCount == 2)
  #expect(client.state.messages.allSatisfy { $0.isAnnoyanceHeld && $0.isAnnoyanceListed })
  try await client.perform(.open(due))
  let important = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"high","actionNeeded":true,"category":"Action","explanation":"Confirm the new appointment","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
  try await client.repository.analyze(due, result: important, attention: true, review: false,
                                      riskBand: .safe, smartTags: [], revision: client.state.analysisPromptVersion)
  try await client.refreshVisible(due)
  #expect(client.state.selected == nil && client.state.messages.map(\.id) == [promo])
  try await client.perform(.list(.smartTag(.important), query: "", more: false))
  #expect(client.state.messages.map(\.id) == [due])
  try await client.perform(.open(due))
  #expect(client.state.selected?.smartTags == [.important])
  #expect(client.state.conversation.map(\.id) == [due])
  let released = try await client.required(due)
  #expect(try await client.currentMessageForNotification(released.id)?.id == due)
  let restarted = makeClient()
  try await restarted.perform(.start)
  #expect(restarted.state.annoyanceRules == [annoyance])
  try await restarted.perform(.list(.inbox, query: "", more: false))
  #expect(restarted.state.messages.map(\.id) == [due])
  try await restarted.perform(.removeAnnoyanceRule(annoyance.id))
  #expect(restarted.state.messages.map(\.id) == [due] && restarted.state.messages.first?.conversationCount == 2)
  #expect(restarted.state.messages.allSatisfy { !$0.isAnnoyanceListed })
  #expect(try await restarted.required(due).smartTags.isEmpty)
  #expect(restarted.events.isEmpty && restarted.transports.isEmpty)
}

@Test func warningDomainUsesTheActualMailbox() {
  var message = MessageItem()
  message.sender = "billing@brand.example"
  message.senderAddress = "fraud@actual.example"
  #expect(message.senderDomain == "actual.example")
  message.senderAddress = ""
  message.sender = "Spotify notices.billing123@account.example>"
  #expect(message.senderDomain == "account.example")
  message.sender = "A Person"
  #expect(message.senderDomain == nil)
  message.sender = "A <sender@one.example>, B <sender@two.example>"
  message.senderAddress = "sender@two.example"
  #expect(message.senderDomain == nil)
}

@Test func onlyEnvelopeListFieldsReachTheTagger() {
  func listMail(_ source: String) -> Bool {
    let message = RemoteMessage(uid: 9, subject: "Studio notes", sender: "editor@example.org",
                                date: Date(timeIntervalSince1970: 0), raw: Data(source.utf8))
    return MailClient.evidence(message, id: "list-fixture", trustedService: nil).hasMailingListHeaders
  }
  #expect(listMail("From: editor@example.org\r\nList-Id: Studio <studio.example.org>\r\n\r\nHello"))
  #expect(listMail("list-unsubscribe:\n <mailto:leave@example.org>, <https://example.org/leave>\n\nHello"))
  #expect(!listMail("List-Unsubscribe: unavailable\nList-Id: <>\n\nBody"))
  #expect(!listMail("Subject: Notes\n\nList-Id: <body.example.org>\r\n\r\nQuoted"))
}
