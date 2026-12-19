import Foundation
import MailIntelligence
import MailStore

public typealias TriageBand = MailStore.RiskBand
public typealias MailSmartTag = MailStore.SmartTag
public typealias MailListSort = MailStore.MailListOrder
public typealias MailAnnoyanceRule = MailStore.AnnoyanceRule

/// These values form the public interface between the native app and local services.
public enum MailScope: Hashable, Codable, Sendable {
    case attention, inbox, all, safeMail, suspiciousMail, scamMail, review, flagged, drafts, outbox, annoyance
    case folder(accountID: String, path: String)
    case accountInbox(accountID: String)
    case smartTag(MailSmartTag)
}

public enum AIMode: String, Codable, Sendable, CaseIterable {
    case hybrid, local, codex
}

public struct AccountSettings: Identifiable, Hashable, Codable, Sendable {
    public var id = UUID().uuidString
    public var name = ""
    public var address = ""
    public var appleMailAccountID: String?
    public var username = ""
    public var imapHost = ""
    public var imapPort = 993
    public var smtpHost = ""
    public var smtpPort = 465
    public var signature = ""
    /// Optional so accounts saved before context prompts were introduced still decode.
    public var summaryBasePrompt: String?
    public var replyBasePrompt: String?
    private struct ActiveProfile: Hashable, Codable, Sendable {
        let accountID, address, text: String
    }
    private var mailboxProfile: ActiveProfile?
    private var styleProfile: ActiveProfile?
    public subscript(profile kind: MailPatternKind) -> String? {
        get {
            let profile = kind == .writing ? styleProfile : mailboxProfile
            guard profile?.accountID == id, profile?.address == address.lowercased() else { return nil }
            return profile?.text
        }
        set {
            let value = newValue.map { ActiveProfile(accountID: id, address: address.lowercased(), text: $0) }
            if kind == .writing { styleProfile = value } else { mailboxProfile = value }
        }
    }
    public var analysisRevision: String {
        AnalysisPromptVersion.forAccount(summaryPrompt: summaryBasePrompt, replyPrompt: replyBasePrompt,
                                         mailboxPatterns: self[profile: .mailbox])
    }
    public static let basePromptLimit = IntelligenceEngine.basePromptLimit
    public var trustedAuthService: String?
    public var sentFolder: String?
    public var draftsFolder: String?
    public var mode: AIMode = .hybrid
    public var automation = false
    public init() {}
}

public struct AppleMailAccountChoice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let addresses: [String]

    public init(id: String, name: String, addresses: [String]) {
        self.id = id
        self.name = name
        self.addresses = addresses
    }
}

public struct AccountMailbox: Identifiable, Codable, Sendable {
    public var settings: AccountSettings
    public var folders: [String]
    public var id: String { settings.id }
    public init(settings: AccountSettings, folders: [String] = []) {
        self.settings = settings
        self.folders = folders
    }
}

public struct AttachmentItem: Identifiable, Hashable, Codable, Sendable {
    public var id = UUID().uuidString
    public var name = ""
    public var byteCount = 0
    public var mimeType = "application/octet-stream"
    public var localURL: URL?
    public init() {}
}

public struct MessageItem: Identifiable, Hashable, Codable, Sendable {
    public var id = UUID().uuidString
    public var accountID = ""
    public var folder = ""
    // Missing keys in previously serialized reader items describe a single message.
    private var conversationKey: String?
    private var memberCount: Int?
    private var sentCopy: Bool?
    public var conversationID: String {
        get { conversationKey ?? "" }
        set { conversationKey = newValue }
    }
    public var conversationCount: Int {
        get { memberCount ?? 1 }
        set { memberCount = newValue }
    }
    public var isConversationSent: Bool {
        get { sentCopy == true }
        set { sentCopy = newValue }
    }
    public var sender = ""
    public var senderAddress = ""
    public var senderDomain: String? {
        // When the address came from this From field, retain its brackets so a
        // malformed or multi-author header cannot become a single trusted-looking domain.
        let useFrom = senderAddress.isEmpty || sender.contains("<\(senderAddress)>")
        return SenderRiskPolicy.senderDomain(useFrom ? sender : senderAddress)
    }
    public var replyTo = ""
    public var recipients = ""
    public var cc = ""
    public var bccRecipients: String?
    public var subject = ""
    public var snippet = ""
    public var body = ""
    public var htmlBody: String?
    // Older serialized reader items have no inline resource map.
    private var contentIDImages: [String: Data]?
    public var inlineImages: [String: Data] {
        get { contentIDImages ?? [:] }
        set { contentIDImages = newValue.isEmpty ? nil : newValue }
    }
    public var savedMessageSummary: String?
    var logicalSummaryKey: String?
    public var savedConversationSummary: String?
    public var conversationSummaryUpdating: Bool?
    public var loadedSummaryRevision: Int?
    public var bodyLoadError: String?
    var bodyIssue: String?
    private var hasUnsubscribeAction: Bool?
    public var unsubscribeAvailable: Bool {
        get { hasUnsubscribeAction == true }
        set { hasUnsubscribeAction = newValue ? true : nil }
    }
    public var unsubscribeListID: String?
    public var unsubscribeRouteKey: String?
    public var date = Date()
    public var isRead = false
    public var isServerDraft = false
    public var isFlagged = false
    public var needsAttention = false
    // Older serialized message items did not carry their verified list rank.
    private var rankedImportant: Bool?
    public var isPriorityForList: Bool {
        get { rankedImportant == true }
        set { rankedImportant = newValue }
    }
    public var requiresReview = false
    // Older serialized items predate the Annoyance List.
    private var annoyanceHeld: Bool?
    private var annoyanceListed: Bool?
    public var isAnnoyanceHeld: Bool {
        get { annoyanceHeld == true }
        set { annoyanceHeld = newValue ? true : nil }
    }
    public var isAnnoyanceListed: Bool {
        get { annoyanceListed == true }
        set { annoyanceListed = newValue ? true : nil }
    }
    public var risk = ""
    public var riskBand: TriageBand?
    public var smartTags: [MailSmartTag] = []
    public var analysisRevision: String?
    public var archiveExcluded = false
    public var importance = ""
    public var explanation = ""
    public var category = ""
    public var proposedFolder = ""
    public var analysisSource = ""
    public var attachments: [AttachmentItem] = []
    public init() {}
}

public extension MailSmartTag {
    var title: String { rawValue.capitalized }
}

public extension MessageItem {
    var riskLabel: String {
        switch riskBand {
        case .safe: "Looks safe"
        case .suspicious: risk == "spam" ? "Suspected spam" : "Suspicious"
        case .scam: "Obvious scam"
        case nil: requiresReview || !analysisSource.isEmpty ? "Needs review" : "Awaiting analysis"
        }
    }

    var hasRiskWarning: Bool { riskBand == .scam || riskBand == .suspicious }

    var displayedSmartTags: [MailSmartTag] {
        guard !smartTags.isEmpty, risk == "ordinary", !hasRiskWarning else { return [] }
        return MailSmartTag.allCases.filter { smartTags.contains($0) }
    }

    var smartTagSummary: String { displayedSmartTags.map(\.title).joined(separator: ", ") }
}

public struct QuotedParagraph: Equatable, Sendable {
    public let depth: Int
    public let text: String
}

public struct OriginalMessage: Hashable, Codable, Sendable {
    public let sender: String
    public let date: Date
    public let body: String

    public init(sender: String, date: Date, body: String) {
        self.sender = sender
        self.date = date
        self.body = body
    }

    private var lines: [String] {
        body.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
    }

    /// Only interpret conventional quote prefixes. A line starting with `>=` or `>5` is prose.
    private func splitPrefix(_ line: String) -> (depth: Int, text: Substring) {
        var rest = line[...]
        var depth = 0
        while rest.first == ">" {
            let marks = rest.prefix { $0 == ">" }
            let afterMarks = rest.dropFirst(marks.count)
            guard afterMarks.isEmpty || afterMarks.first == " " || afterMarks.first == "\t" else { break }
            depth += marks.count
            rest = afterMarks.dropFirst()
        }
        return (depth, rest)
    }

    /// Consecutive lines at the same depth share a text view, including their paragraph breaks.
    public var paragraphs: [QuotedParagraph] {
        var result: [QuotedParagraph] = []
        var group: [Substring] = []
        var depth = 0
        for line in lines {
            let parsed = splitPrefix(line)
            if !group.isEmpty, parsed.depth != depth {
                result.append(QuotedParagraph(depth: depth, text: group.joined(separator: "\n")))
                group.removeAll(keepingCapacity: true)
            }
            depth = parsed.depth
            group.append(parsed.text)
        }
        if !group.isEmpty { result.append(QuotedParagraph(depth: depth, text: group.joined(separator: "\n"))) }
        return result
    }

    var attribution: String { "On \(date.formatted()), \(sender) wrote:" }

    var outgoingText: String {
        guard !body.isEmpty else { return attribution }
        let quoted = lines.map { line in
            splitPrefix(line).text.allSatisfy(\.isWhitespace) ? "" : "> " + line
        }
        return attribution + "\n" + quoted.joined(separator: "\n")
    }
}

public struct ComposeDraft: Identifiable, Hashable, Codable, Sendable {
    public var id = UUID().uuidString
    public var accountID = ""
    public var to = ""
    public var cc = ""
    public var bcc = ""
    public var subject = ""
    public var body = ""
    public var signature: String?
    public var originalMessage: OriginalMessage?
    public var attachments: [URL] = []
    public var inReplyToID: String?
    public init() {}

    public var canReplaceReplyText: Bool {
        originalMessage != nil || body.isEmpty
    }

    public var outgoingText: String {
        [body, signature, originalMessage?.outgoingText].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// Recover only the suffix that the old reply constructor produced for this exact source.
    /// An edited or unidentified signature stays in the opaque draft, safe from AI replacement.
    mutating func recoverLegacyReply(original: OriginalMessage, accountSignature: String) {
        guard inReplyToID != nil, originalMessage == nil, signature == nil else { return }
        let oldQuote = original.body.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        let signatureBlock = accountSignature.isEmpty ? "" : accountSignature + "\n\n"
        let tail = "\n\n" + signatureBlock + original.attribution + "\n" + oldQuote
        guard body.hasSuffix(tail) else { return }
        let authored = String(body.dropLast(tail.count))
        guard !accountSignature.isEmpty || authored.isEmpty else { return }
        body = authored
        originalMessage = original
        signature = accountSignature.isEmpty ? nil : accountSignature
    }
}

public struct FilingRule: Identifiable, Hashable, Codable, Sendable {
    public var id = UUID().uuidString
    public var accountID = ""
    public var sender = ""
    public var destination = ""
    public var category = ""
    public var exactSubject: String?
    public var enabled = false
    public init() {}
}

public struct FilingSuggestion: Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
        public let account, sender, subject, destination: String
    }
    public let id: ID
    public let exampleID: String
    public var count: Int

    public func draft(availableFolders: [String]) -> FilingRule {
        var rule = FilingRule()
        rule.accountID = id.account
        rule.sender = id.sender
        rule.exactSubject = id.subject
        rule.destination = availableFolders.contains(id.destination) ? id.destination : ""
        return rule
    }
}

public struct AuditItem: Identifiable, Hashable, Codable, Sendable {
    public var id = UUID().uuidString
    public var date = Date()
    public var title = ""
    public var detail = ""
    public var canUndo = false
    public init() {}
}

public struct ChatAnswer: Hashable, Codable, Sendable {
    public var text: String
    public var citations: [String]
    public init(text: String, citations: [String] = []) {
        self.text = text
        self.citations = citations
    }
}

public struct AccountSyncStatus: Sendable {
    public var lastInboxCheck: Date?
    public var issue: String?
    public var remainingInboxHeaders: Int?

    public init(lastInboxCheck: Date? = nil, issue: String? = nil, remainingInboxHeaders: Int? = nil) {
        self.lastInboxCheck = lastInboxCheck
        self.issue = issue
        self.remainingInboxHeaders = remainingInboxHeaders
    }
}

public struct ThreadSummaryProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case queued(ahead: Int?), generating, complete, waitingForModel, retry(Date), paused
    }

    public let conversationID: String
    public let completed: Int
    public let total: Int
    public let promoted: Int
    public var prioritized: Bool { promoted > 0 }
    public var hasUnprioritized: Bool { promoted < total - completed }
    public let phase: Phase

    public init(conversationID: String, completed: Int, total: Int, promoted: Int, phase: Phase) {
        self.conversationID = conversationID
        self.completed = completed
        self.total = total
        self.promoted = promoted
        self.phase = phase
    }
}

public struct ClientState: Sendable {
    public var shouldShowWelcome = false
    public var profileRevision = 0
    public var mailSummaryRevision = 0
    public var accounts: [AccountMailbox] = []
    public var unreadTodayByAccount: [String: Int] = [:]
    public var appleMailAccounts: [AppleMailAccountChoice] = []
    public var messages: [MessageItem] = []
    public var selected: MessageItem? {
        didSet {
            if selected?.conversationID != threadSummaryProgress?.conversationID { threadSummaryProgress = nil }
        }
    }
    public var threadSummaryProgress: ThreadSummaryProgress?
    public var conversation: [MessageItem] = []
    public var hasMore = false
    public var connectedSearchNote: String?
    public var drafts: [ComposeDraft] = []
    public var serverDrafts: [MessageItem] = []
    public var editingDraft: ComposeDraft?
    public var outbox: [ComposeDraft] = []
    public var outboxStatus: [String: String] = [:]
    public var rules: [FilingRule] = []
    public var annoyanceRules: [MailAnnoyanceRule] = []
    public var unsubscribeJobs: [UnsubscribeJob] = []
    public var evaluationStatus = ""
    public var activity: [AuditItem] = []
    public var cloudPayloads: [AuditItem] = []
    public var summary = ""
    public var answer: ChatAnswer?
    public var budget = 10.0
    public var spending = 0.0
    public var hasAPIKey = false
    public var codexStatus = "Checking Codex CLI…"
    public var codexReady: Bool?
    public var cloudModel = "gpt-6.2-sol"
    public var modelStatus = "Checking model availability…"
    public var modelInstalled = false
    public var isInstallingModel = false
    public var analysisPromptVersion = ""
    public var archiveAnalysisStatus = "Waiting to check available capacity."
    public var status = ""
    public var busy = false
    public var syncProgress: String?
    public var syncFailure: String?
    public var accountSync: [String: AccountSyncStatus] = [:]
    public init() {}
}

public enum ClientAction: Sendable {
    case start, dismissWelcome, synchronize, searchServer
    case discoverAppleMailAccounts
    case connectAppleMailAccount(id: String, address: String)
    case list(MailScope, query: String, more: Bool, risk: TriageBand? = nil, sort: MailListSort = .newest,
              unreadToday: Bool = false), open(String)
    case saveAccount(AccountSettings, password: String), removeAccount(String)
    case editServerDraft(String)
    case saveDraft(ComposeDraft), discardDraft(String), send(ComposeDraft)
    case read(String, Bool), flag(String, Bool), move(String, folder: String)
    case retryAnalysis(String), prioritizeThreadSummaries(String), returnToDraft(String)
    case correct(String, attention: Bool, review: Bool)
    case reviewPrediction(String, correct: Bool, missedUrgent: Bool)
    case summarize(String), ask(String, accountID: String?, continuing: [String] = [])
    case saveRule(FilingRule), removeRule(String), undo(String)
    case addAnnoyanceRule(MailAnnoyanceRule.Kind, String), removeAnnoyanceRule(String)
    case unsubscribe(String), finishUnsubscribe(String)
    case createFolder(accountID: String, path: String)
    case setCloud(key: String?, model: String, budget: Double), clearPayloads
    case installModel, removeModel
}
