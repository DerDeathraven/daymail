import Combine
import Foundation
import MailIntelligence
import MailStore
import MailTransportKit

struct CloudPreferences: Codable, Sendable {
  var model = "gpt-6.2-sol"
  var budget = 10.0
}
struct ReviewLabel: Codable, Sendable {
  var message: String
  var account: String
  var correct: Bool
  var missedUrgent: Bool
}
struct FilingEvent: Codable, Sendable {
  var display: AuditItem
  var message: String?
  var origin: MailLocation?
  var destination: MailLocation?
}
struct DraftCopy: Codable, Sendable {
  var draft: ComposeDraft
  var location: MailLocation
}
struct OutboxEntry: Codable, Sendable {
  enum Phase: String, Codable {
    case queued, submitting, uncertain, rejected, accepted, savingCopy, done
  }
  var draft: ComposeDraft
  var phase: Phase
  var note: String
  var smtpMessageID: String?
  var replyParentMessageID: String?
}
struct Correction: Codable, Sendable {
  var attention: Bool
  var review: Bool
}
struct StoredAssessment: Codable, Sendable {
  var result: TriageResult?
  var correction: Correction?
  var ownerRule: FilingRule?
}
struct MailHeader: Codable, Sendable {
  var to, cc, replyTo: [String]
  var messageID: String?
  var references: [String]
  var bcc: [String]?
}
struct ScopeMarker: Codable, Sendable {
  var validity: UInt32
  var highUID: UInt32
  var linkedAt: Date?
}

@MainActor
public final class MailClient: ObservableObject {
  @Published public var state = ClientState()
  @Published public internal(set) var dotAccess = DotAccessState()
  var dotGrants: [String: DotGrant] = [:]
  var dotChecks: [String: [String: Date]] = [:]
  var dotSession: DotSession?
  var dotListener: DotListener?
  var environment = MailClientEnvironment()
  nonisolated let diagnostics: DiagnosticJournal
  let directory: URL
  var repository: (any MailRepository)!
  var intelligence: IntelligenceEngine!
  public var beforeOpeningStore: (@MainActor () async throws -> Void)?
  var alertMode: @MainActor () -> MailAlertMode? = { nil }
  var deliverAlert: (@MainActor (MailAlertEvent) async throws -> Void)?
  var deliveringAlertIDs = Set<String>()
  var alertDeliveryFailed = false
  var isAlertWorker = false
  var alertAssessmentTask: Task<Void, Never>?
  var mayCheckAppleMail: @MainActor () -> Bool = { true }
  private var startupTask: Task<Void, Error>?
  var started = false, syncing = false, analyzing = false, draining = false
  var operationIDs = Set<String>()
  var saveTokens = [String: UUID]()
  var accounts: [String: AccountMailbox] = [:]
  var roles: [String: [String: String]] = [:]
  var indexedArchiveRoles: [UUID: [String: String]] = [:]
  var transports: [String: any MailTransport] = [:]
  var connectingAppleMailIDs = Set<String>()
  var discoveryRequest: UUID?
  var events = [String: FilingEvent]()
  var labels = [String: ReviewLabel]()
  var entries = [String: OutboxEntry]()
  var unsubscribeJobs = [String: UnsubscribeJob]()
  var unsubscribeTasks = [String: Task<Void, Never>]()
  var deferredUnsubscribeReceipts = [String: Set<String>]()
  var draftCopies = [String: DraftCopy]()
  var markers = [String: ScopeMarker]()
  var flagIntents: [String: FlagIntent] = [:]
  var flagWrites: [String: Task<Void, Error>] = [:]
  var flagChangesDuringRefresh: Set<String>?
  var flagCursor: [String: Int] = [:]
  var secondaryFolderCursor: [String: Int] = [:]
  var lastSecondaryFolderCheck: [String: ContinuousClock.Instant] = [:]
  var lastFolderDiscovery: [String: Date] = [:]
  var lastProviderRequest: [String: Date] = [:]
  var headerBacklogs = Set<String>()
  var syncTask: Task<Void, Error>?
  var manualSyncRequested = false
  var markerWrite: Task<Void, Error>?
  var syncIssues: [String: String] = [:]
  var scope: MailScope = .inbox, query = "", limit = 100
  var listUnreadToday = false
  var lastListedDay: DateInterval?
  var listRisk: TriageBand?, listSort: MailListSort = .newest
  var serverSearchRequest: UUID?
  var serverMatches: [ConnectedMailboxMatches] = []
  var moreServerHeaders = false
  var selectionRequest: String?
  var selectionGeneration = 0
  var listGeneration = 0
  var timer: Task<Void, Never>?, idleTasks: [String: Task<Void, Never>] = [:]
  var riskScan: Task<Void, Never>?
  var archiveTimer: Task<Void, Never>?
  var profileTimer: Task<Void, Never>?
  var analysisWakeRequested = false
  var activeSummaryConversationID: String?
  var summaryProgressGeneration = 0
  var summaryWorkerPaused = false
  var preferences = CloudPreferences()
  static let apiKeyID = UUID(uuidString: "4244E11D-B8C5-4A08-BF03-C697B7E33637")!

  public convenience init() {
    self.init(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "Daymail", directoryHint: .isDirectory))
  }
  public init(directory: URL) {
    self.directory = directory
    diagnostics = DiagnosticJournal(directory: directory)
  }
  func start() async throws {
    if let startupTask { return try await startupTask.value }
    guard !started else { return }
    let task = Task {
      self.diagnose("Mailbox startup", "Started")
      do {
        try await self.beforeOpeningStore?()
        try await self.loadMailbox()
        self.diagnose("Mailbox startup", "Ready · accounts=\(self.accounts.count)")
      } catch {
        self.diagnose("Mailbox startup", error: error)
        throw error
      }
    }
    startupTask = task
    defer { startupTask = nil }
    try await task.value
    started = true
  }

  private func loadMailbox() async throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let databaseFile = directory.appending(path: "Mail.sqlite")
    repository = try await Task.detached(priority: .userInitiated) {
      try MessageStore(file: databaseFile)
    }.value
    intelligence = try IntelligenceEngine(directory: directory.appending(path: "Intelligence"))
    if !isAlertWorker {
      for f in try await repository.values(FlagIntent.self, bucket: "flags") { flagIntents[f.id] = f }
      let history = try await repository.values(FilingEvent.self, bucket: "activity")
      for event in history { events[event.display.id] = event }
      state.activity = events.values.map(\.display).sorted { $0.date > $1.date }
      for copy in try await repository.values(DraftCopy.self, bucket: "draftcopy") { draftCopies[copy.draft.id] = copy }
    }
    for a in try await repository.values(AccountMailbox.self, bucket: "account") {
      accounts[a.id] = a
      if let date = try? await repository.value(Date.self, bucket: "inbox-check", key: a.id) {
        state.accountSync[a.id, default: .init()].lastInboxCheck = date
      }
    }
    for e in try await repository.values(ReviewLabel.self, bucket: "evaluation-v1") {
      labels[e.message] = e
    }
    for e in try await repository.values(OutboxEntry.self, bucket: "outbox") {
      entries[e.draft.id] = e
    }
    if isAlertWorker {
      // Body fetches may stage a receipt for the foreground app to verify later.
      for job in try await repository.values(UnsubscribeJob.self, bucket: "unsubscribe") { unsubscribeJobs[job.id] = job }
    } else {
      try await restoreUnsubscribeJobs()
    }
    preferences =
      try await repository.values(CloudPreferences.self, bucket: "preferences").first
      ?? CloudPreferences()
    roles =
      try await repository.values([String: [String: String]].self, bucket: "roles").first ?? [:]
    markers = try await repository.values([String: ScopeMarker].self, bucket: "sync").first ?? [:]
    try await restoreDotGrants()
    state.analysisPromptVersion = AnalysisPromptVersion.current
    state.rules = try await repository.values(FilingRule.self, bucket: "rule")
    if isAlertWorker { return }
    for account in accounts.values {
      try await updateArchiveExclusions(account)
    }
    state.annoyanceRules = try await repository.annoyanceRules()
    state.drafts = try await repository.values(ComposeDraft.self, bucket: "draft").filter {
      entries[$0.id] == nil
    }
    refreshState()
    try await refreshAI()
    try await list()
    // Remember the initial decision even if an account is later added or removed.
    if let show = try await repository.value(Bool.self, bucket: "onboarding", key: "showWelcome") {
      state.shouldShowWelcome = show
    } else {
      let show = accounts.isEmpty
      try await repository.put(show, bucket: "onboarding", key: "showWelcome")
      state.shouldShowWelcome = show
    }
    guard environment.schedulesBackgroundWork else { return }
    await recoverUnsubscribeConfirmations()
    try await recoverRejectedUnsubscribes()
    resumeQueuedUnsubscribes()
    scheduleRiskScan()
    startProfileMaintenance()
    archiveTimer = Task(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        guard self != nil else { return }
        await self?.processAnalysis(archiveLimit: 6, profileLimit: 2, mailSummaryLimit: 4)
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
      }
    }
    scheduleNextSync(after: .zero)
  }

  public func perform(_ action: ClientAction) async throws {
    if case .start = action {
      try await start()
      return
    }
    if !started { try await start() }
    do { try await performStarted(action) }
    catch {
      if !(error is CancellationError) { diagnose(action.diagnosticEvent, error: error) }
      throw error
    }
  }

  private func performStarted(_ action: ClientAction) async throws {
    switch action {
    case .start: break
    case .dismissWelcome:
      try await repository.put(false, bucket: "onboarding", key: "showWelcome")
      state.shouldShowWelcome = false
    case .discoverAppleMailAccounts: try await discoverAppleMailAccounts()
    case .connectAppleMailAccount(let id, let address):
      try await connectAppleMailAccount(id: id, address: address)
    case .synchronize: try await sync()
    case .list(let newScope, let q, let more, let risk, let sort, let unreadToday):
      try Task.checkCancellation()
      let changed = scope != newScope || query != q || risk != listRisk || sort != listSort || unreadToday != listUnreadToday
      if scope != newScope || query != q {
        serverSearchRequest = nil
        serverMatches.removeAll()
        moreServerHeaders = false
        state.connectedSearchNote = nil
      }
      scope = newScope
      query = q
      listRisk = risk
      listSort = sort
      listUnreadToday = unreadToday
      limit = more && !changed ? limit + 100 : 100
      if more, !changed, moreServerHeaders, risk == nil, !serverMatches.isEmpty {
        let request = UUID()
        serverSearchRequest = request
        try await importSearchHeaders(for: serverMatches, request: request)
      }
      try await list()
    case .searchServer:
      try await searchConnectedMailboxes()
    case .open(let id): try await openMessage(id)
    case .saveAccount(let a, let pw): try await saveAccount(a, password: pw)
    case .removeAccount(let id): try await disconnect(id)
    case .editServerDraft(let id): try await editServerDraft(id)
    case .saveDraft(let draft): try await saveDraft(draft)
    case .discardDraft(let id): try await discardDraft(id)
    case .send(let draft): try await enqueue(draft)
    case .returnToDraft(let id): try await returnToDraft(id)
    case .read(let id, let seen): try await flags(id, read: seen, flag: nil)
    case .flag(let id, let flagged): try await flags(id, read: nil, flag: flagged)
    case .move(let id, let folder): try await move(id, to: folder, automatic: false)
    case .correct(let id, let attention, let review):
      var record = try await required(id)
      let original = try await hydrate(record)
      if record.needsRiskBackfill {
        try await updateCachedRisk(record, message: original)
        record = try await required(id)
      }
      let correction = Correction(attention: attention, review: review)
      if let key = await contentKey(original) {
        try await repository.put(
          correction, bucket: "corrected-" + record.location.account.uuidString, key: key)
      }
      try await applyCorrection(correction, to: id)
      try await log("Classification corrected", record.subject)
      try await refreshVisible(id)
    case .retryAnalysis(let id):
      _ = try await hydrate(try await required(id))
      try await repository.queueAnalysis(id)
      try await refreshVisible(id)
      analysisWakeRequested = true
      await processAnalysis()
    case .prioritizeThreadSummaries(let id):
      guard selectionRequest == id, let anchor = state.selected, anchor.id == id else { throw CancellationError() }
      let count = try await repository.promoteMailSummaries(for: id, held: anchor.isAnnoyanceHeld)
      guard count > 0 else {
        await refreshThreadSummaryProgress()
        throw CancellationError()
      }
      if selectionRequest == id, state.selected?.id == id {
        state.status = count == 1 ? "Moved 1 email summary to the front of the queue." :
          "Moved \(count) email summaries to the front of the queue."
      }
      analysisWakeRequested = true
      Task(priority: .utility) { await self.processAnalysis() }
      await refreshThreadSummaryProgress()
    case .reviewPrediction(let id, let correct, let missed):
      let r = try await required(id)
      guard assessment(r).result != nil else { throw StoreError("Analyze this message first.") }
      let evaluation = ReviewLabel(
        message: id, account: r.location.account.uuidString, correct: correct, missedUrgent: missed)
      try await repository.put(evaluation, bucket: "evaluation-v1", key: id)
      labels[id] = evaluation
      refreshState()
    case .saveRule(var rule):
      rule.sender = rule.sender.trimmingCharacters(in: .whitespacesAndNewlines)
      guard accounts[rule.accountID]?.folders.contains(rule.destination) == true,
        rule.sender.range(of: #"^[^\s<>,;@]+@[^\s<>,;@]+$"#, options: .regularExpression) != nil,
        !unsafeDestination(rule.destination, account: rule.accountID)
      else { throw StoreError("Choose a filing folder and an exact sender address.") }
      if let subject = rule.exactSubject {
        guard !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          subject.rangeOfCharacter(from: .newlines) == nil
        else { throw StoreError("Enter the full subject line for this filter.") }
        rule.category = ""
      }
      try await repository.put(rule, bucket: "rule", key: rule.id)
      state.rules.removeAll { $0.id == rule.id }
      state.rules.append(rule)
    case .removeRule(let id):
      try await repository.remove(bucket: "rule", key: id)
      state.rules.removeAll { $0.id == id }
    case .addAnnoyanceRule(let kind, let value):
      try await repository.addAnnoyanceRule(MailAnnoyanceRule(kind: kind, value: value))
      try await refreshAnnoyanceList()
    case .removeAnnoyanceRule(let id):
      try await repository.removeAnnoyanceRule(id)
      try await refreshAnnoyanceList()
    case .unsubscribe(let id): try await startUnsubscribe(messageID: id)
    case .finishUnsubscribe(let id): try await finishUnsubscribe(id)
    case .undo(let id): try await undo(id)
    case .createFolder(let account, let path):
      try await transport(account).createFolder(path)
      try await refreshFolders(account)
    case .summarize(let id): try await summarize(id)
    case .ask(let q, let account, let ids): try await chat(q, account: account, continuing: ids)
    case .setCloud(let key, let model, let budget):
      guard budget.isFinite, (0...10000).contains(budget),
        ["gpt-6.2-sol", "gpt-6.2-astra"].contains(model)
      else { throw StoreError("Choose a supported cloud model and a valid budget.") }
      if let key {
        if key.isEmpty {
          try environment.clearPassword(Self.apiKeyID)
        } else {
          try environment.setPassword(key, Self.apiKeyID)
        }
      }
      preferences = CloudPreferences(model: model, budget: budget)
      try await repository.put(preferences, bucket: "preferences", key: "cloud")
      refreshAPIKeyStatus()
      try await refreshAI()
    case .installModel:
      guard !state.isInstallingModel else { return }
      state.isInstallingModel = true
      state.modelStatus = "Downloading and verifying the local model…"
      do { try await intelligence.installModel() } catch {
        state.isInstallingModel = false
        try await refreshAI()
        throw error
      }
      state.isInstallingModel = false
      try await refreshAI()
      Task { await self.processAnalysis(mailSummaryLimit: 4) }
    case .removeModel:
      try await intelligence.removeModel()
      try await refreshAI()
    case .clearPayloads:
      try await intelligence.clearCloudHistory()
      try await refreshAI()
    }
  }
  func refreshState() {
    refreshUnsubscribeJobs()
    state.accounts = accounts.values.sorted {
      $0.settings.name.localizedStandardCompare($1.settings.name) == .orderedAscending
    }
    state.outbox = entries.values.filter { $0.phase != .done }.map(\.draft).sorted { $0.id < $1.id }
    state.outboxStatus = entries.mapValues {
      $0.note.isEmpty ? $0.phase.rawValue.capitalized : $0.note
    }
    let categories = FilingValidation.approvedLocalCategories.sorted()
    state.evaluationStatus =
      categories.isEmpty
      ? "AI-chosen folders need your approval. Exact sender and subject filters can run automatically."
      : "Validated for local automatic filing: " + categories.joined(separator: ", ")
        + ". Other categories remain suggestions."
    let paused = state.accounts.filter { !passesFeedbackGate($0.id) }.map { $0.settings.name }
    if !paused.isEmpty {
      state.evaluationStatus += " Paused after feedback: " + paused.joined(separator: ", ") + "."
    }
  }
  func passesFeedbackGate(_ account: String) -> Bool {
    let cases = labels.values.filter { $0.account == account }
    return !cases.contains(where: \.missedUrgent)
      && cases.filter(\.correct).count * 100 >= 99 * cases.count
  }
  public func refreshAPIKeyStatus() {
    state.hasAPIKey = (try? environment.getPassword(Self.apiKeyID)) != nil
  }
  public func refreshCodexStatus() async {
    let status = await environment.codexStatus()
    if !Task.isCancelled {
      state.codexStatus = status.message
      state.codexReady = status == .ready
    }
  }
  func refreshAI() async throws {
    await updateSummaryModelAvailability(await intelligence.modelInstalled())
    if !state.isInstallingModel {
      state.modelStatus =
        state.modelInstalled ? "Ready on this Mac" : "Local model needs installation"
    }
    state.budget = preferences.budget
    state.cloudModel = preferences.model
    state.spending = await intelligence.monthlySpendUSD()
    state.cloudPayloads = try await intelligence.cloudHistory().map { r in
      var item = AuditItem()
      item.id = r.id.uuidString
      item.date = r.date
      item.title = r.provider == .codex ? "Codex CLI" : "OpenAI API · " + r.model
      item.detail = r.payload
      return item
    }.sorted { $0.date > $1.date }
  }
  func required(_ id: String) async throws -> IndexedMessage {
    guard let message = try await repository.message(id) else {
      throw StoreError("This message has moved or is no longer cached.")
    }
    return message
  }
  nonisolated func assessment(_ r: IndexedMessage, decoder: JSONDecoder = JSONDecoder()) -> StoredAssessment {
    r.analysis.flatMap { try? decoder.decode(StoredAssessment.self, from: $0) }
      ?? StoredAssessment()
  }
  func applyCorrection(_ correction: Correction, to id: String) async throws {
    // Merge with a concurrently finished assessment without changing its prompt revision.
    for _ in 0..<4 {
      let row = try await required(id)
      var stored = assessment(row)
      stored.correction = correction
      let committed = try await repository.correctAssessment(row, result: JSONEncoder().encode(stored),
        attention: correction.attention, review: correction.review, riskBand: stored.band(complete: row.complete),
        smartTags: correction.review ? [] : row.storedSmartTags.filter { correction.attention || $0 != .important })
      if committed { return }
    }
    throw StoreError("This assessment is changing. Please try the correction again.")
  }
  func log(
    _ title: String, _ detail: String, message: String? = nil, origin: MailLocation? = nil,
    destination: MailLocation? = nil
  ) async throws {
    var item = AuditItem()
    item.title = title
    item.detail = detail
    item.canUndo = origin != nil && destination != nil
    let e = FilingEvent(display: item, message: message, origin: origin, destination: destination)
    try await repository.put(e, bucket: "activity", key: item.id)
    recordActivity(e)
  }

  /// Commits can finish out of order, and a verified move replaces its earlier audit entry.
  func recordActivity(_ event: FilingEvent) {
    let item = event.display
    let previous = events.updateValue(event, forKey: item.id)
    var history = state.activity
    if previous != nil { history.removeAll { $0.id == item.id } }
    let position = history.firstIndex { $0.date <= item.date } ?? history.endIndex
    history.insert(item, at: position)
    state.activity = history
  }
}
