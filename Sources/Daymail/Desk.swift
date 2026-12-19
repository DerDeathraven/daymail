import SwiftUI
import AppKit
import DaymailBridge

@MainActor
final class Desk: ObservableObject {
    @Published var location: Destination = .mail(.inbox) {
        didSet { if location != oldValue { unreadToday = false } }
    }
    @Published var unreadToday = false
    @Published var ruleAccount: String?
    @Published var rulesTab = RulesTab.suggestions
    @Published var search = ""
    @Published var riskFilter: TriageBand?
    @Published var sortOrder: MailListSort = .newest
    @Published var sheet: DeskSheet?
    @Published var failure: String?
    @Published var turns: [MailChatTurn] = []
    @Published var chatAccountID: String?
    @Published var chatRunning = false
    private enum ManualCheck { case idle, requested, visible }
    @Published private var manualCheck = ManualCheck.idle
    var syncing: Bool { manualCheck != .idle }
    var manualCheckVisible: Bool { manualCheck == .visible }
    @Published var unsubscribeFeedbackMessageID: String?
    enum ContextCopyStatus { case preparing, copied }
    @Published var contextCopyStatus: ContextCopyStatus?
    private var contextCopyRequest = UUID()
    private let pasteboard: NSPasteboard
    @Published var starting = true
    let client: MailClient
    private(set) var notificationReturnLocation: Destination = .mail(.inbox)

    init(client: MailClient, pasteboard: NSPasteboard = .general) {
        self.client = client
        self.pasteboard = pasteboard
    }

    func openInbox(_ scope: MailScope, unreadOnly: Bool = false) {
        location = .mail(scope)
        search = ""
        riskFilter = nil
        unreadToday = unreadOnly
    }

    func showFilingSuggestions(account: String?) {
        ruleAccount = account
        rulesTab = .suggestions
        location = .rules
    }

    func showNotificationMessage(_ id: String) {
        // A restored workspace can finish onboarding checks before the preview hands off.
        if case .welcome = sheet { sheet = nil }
        if !location.isNotificationMessage { notificationReturnLocation = location }
        location = .notificationMessage(id)
    }

    func run(_ action: ClientAction) async {
        do { try await client.perform(action) }
        catch is CancellationError {}
        catch { failure = error.localizedDescription }
    }

    func copyAIContext(for message: MessageItem) async {
        let request = UUID()
        contextCopyRequest = request
        contextCopyStatus = .preparing
        let changeCount = pasteboard.changeCount
        do {
            let markdown = try await client.aiContextMarkdown(for: message)
            try Task.checkCancellation()
            guard contextCopyRequest == request else { return }
            // A body download can outlast a newer Copy in this or another app.
            guard pasteboard.changeCount == changeCount else {
                contextCopyStatus = nil
                failure = "The clipboard changed while the email was loading. Choose Copy as AI Context again to replace it."
                return
            }
            pasteboard.clearContents()
            guard pasteboard.setString(markdown, forType: .string) else {
                contextCopyStatus = nil
                failure = "Daymail couldn’t write to the clipboard. Try copying the email again."
                return
            }
            contextCopyStatus = .copied
        } catch {
            guard contextCopyRequest == request else { return }
            contextCopyStatus = nil
            if !(error is CancellationError) { failure = "Couldn’t copy the email. " + error.localizedDescription }
        }
    }

    func sync() async {
        guard !syncing, !client.state.accounts.isEmpty else { return }
        manualCheck = .requested
        let feedback = Task {
            try await Task.sleep(for: .milliseconds(600))
            try Task.checkCancellation()
            manualCheck = .visible
        }
        defer {
            feedback.cancel()
            manualCheck = .idle
        }
        await run(.synchronize)
    }

    var activeRisk: TriageBand? {
        get { location.isGlobalMailView ? location.riskBand : riskFilter }
        set {
            if location.isGlobalMailView {
                switch newValue {
                case .safe: location = .mail(.safeMail)
                case .suspicious: location = .mail(.suspiciousMail)
                case .scam: location = .mail(.scamMail)
                case nil: location = .mail(.all)
                }
            } else {
                riskFilter = newValue
            }
        }
    }

    var locationTitle: String {
        if case let .mail(.accountInbox(accountID)) = location, let settings = account(accountID) {
            return (settings.name.isEmpty ? settings.address : settings.name) + " Inbox"
        }
        return location.title
    }

    func refreshList(more: Bool = false) async {
        if case let .mail(scope) = location {
            let mailbox: MailScope = location.isGlobalMailView ? .all : scope
            await run(.list(mailbox, query: search, more: more, risk: activeRisk, sort: sortOrder, unreadToday: unreadToday))
        }
    }

    func compose(_ initial: ComposeDraft? = nil) {
        guard !client.state.accounts.isEmpty else { sheet = .account(AccountSettings()); return }
        var draft = initial ?? ComposeDraft()
        if draft.accountID.isEmpty {
            switch location {
            case .mail(.accountInbox(let id)), .mail(.folder(let id, _)):
                draft.accountID = id
            case .mail:
                draft.accountID = client.state.messages.first { $0.id == client.state.selected?.id }?.accountID
                    ?? client.state.accounts[0].id
            default:
                draft.accountID = client.state.selected?.accountID ?? client.state.accounts[0].id
            }
        }
        if initial == nil, let signature = account(draft.accountID)?.signature, !signature.isEmpty {
            draft.signature = signature
        }
        sheet = .compose(draft)
    }

    func editServerDraft(_ id: String) async {
        do {
            try await client.perform(.editServerDraft(id))
            if let draft = client.state.editingDraft { compose(draft) }
        } catch { failure = error.localizedDescription }
    }

    func account(_ id: String) -> AccountSettings? {
        client.state.accounts.first { $0.id == id }?.settings
    }

    func reply(to message: MessageItem, mode: ReplyMode) {
        var draft = ComposeDraft()
        draft.accountID = message.accountID
        draft.subject = mode.subject(message.subject)
        if mode != .forward {
            draft.inReplyToID = message.id
            draft.to = message.isConversationSent ? message.recipients :
                [message.replyTo, message.senderAddress, message.sender].first { !$0.isEmpty } ?? ""
        }
        if mode == .replyAll {
            let mine = Set(client.state.accounts.map { $0.settings.address.lowercased() })
            var seen = mine.union(recipientList(draft.to).map { emailAddress($0).lowercased() })
            draft.cc = recipientList(message.recipients + "," + message.cc)
                .filter { !$0.isEmpty && seen.insert(emailAddress($0).lowercased()).inserted }
                .joined(separator: ", ")
        }
        let signature = account(message.accountID)?.signature ?? ""
        draft.signature = signature.isEmpty ? nil : signature
        draft.originalMessage = OriginalMessage(sender: message.sender, date: message.date, body: message.body)
        if mode == .forward { draft.attachments = message.attachments.compactMap(\.localURL) }
        compose(draft)
    }

    func openMailURL(_ url: URL) {
        guard let draft = ComposeDraft(mailURL: url) else { return }
        compose(draft)
    }

    private func recipientList(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func emailAddress(_ text: String) -> String {
        if let begin = text.lastIndex(of: "<"), let end = text.lastIndex(of: ">"), begin < end {
            return String(text[text.index(after: begin)..<end])
        }
        return text
    }
}

enum ReplyMode {
    case reply, replyAll, forward

    func subject(_ value: String) -> String {
        let prefix = self == .forward ? "Fwd:" : "Re:"
        return value.lowercased().hasPrefix(prefix.lowercased()) ? value : "\(prefix) \(value)"
    }
}

enum DeskSheet: Identifiable {
    case welcome
    case compose(ComposeDraft), account(AccountSettings), rule(FilingRule, reviewingSuggestion: Bool = false), folder(String), correct(MessageItem)
    case appleMailAccounts
    case annoyanceList(sender: String?)
    var id: String {
        switch self {
        case .welcome: "welcome"
        case .compose(let draft): "compose-" + draft.id
        case .account(let account): "account-" + account.id
        case .appleMailAccounts: "apple-mail-accounts"
        case .annoyanceList(let sender): "annoyance-" + (sender ?? "manage")
        case .rule(let rule, _): "rule-" + rule.id
        case .folder(let id): "folder-" + id
        case .correct(let message): "correct-" + message.id
        }
    }
}

enum RulesTab { case suggestions, saved }

enum Destination: Hashable {
    case mail(MailScope), chat, rules, activity, citedMessage(String), ruleExample(String), notificationMessage(String)

    var isInbox: Bool {
        switch self {
        case .mail(.inbox), .mail(.accountInbox): true
        default: false
        }
    }

    static let riskFilters: [Destination] = [.mail(.all), .mail(.safeMail), .mail(.suspiciousMail), .mail(.scamMail)]
    var isGlobalMailView: Bool { Self.riskFilters.contains(self) }

    var isNotificationMessage: Bool {
        if case .notificationMessage = self { return true }
        return false
    }

    var riskBand: TriageBand? {
        switch self {
        case .mail(.safeMail): .safe
        case .mail(.suspiciousMail): .suspicious
        case .mail(.scamMail): .scam
        default: nil
        }
    }

    var title: String {
        switch self {
        case .mail(.attention): "Needs Attention"
        case .mail(.inbox): "All Inboxes"
        case .mail(.annoyance): "Annoyance List"
        case .mail(.accountInbox): "Inbox"
        case .mail(.all): "All Mail"
        case .mail(.safeMail): "Safe"
        case .mail(.suspiciousMail): "Suspicious"
        case .mail(.scamMail): "Obvious Scam"
        case let .mail(.smartTag(tag)): tag.title
        case .mail(.review): "Review"
        case .mail(.flagged): "Flagged"
        case .mail(.drafts): "Drafts"
        case .mail(.outbox): "Outbox"
        case let .mail(.folder(_, path)): path
        case .citedMessage: "Source Message"
        case .ruleExample: "Filing Example"
        case .notificationMessage: "Message"
        case .chat: "Ask Mail"
        case .rules: "Filing Rules"
        case .activity: "Activity"
        }
    }

    var symbol: String {
        switch self {
        case .mail(.attention): "sun.max"
        case .mail(.inbox): "tray.full"
        case .mail(.annoyance): "bell.slash"
        case .mail(.accountInbox): "at"
        case .mail(.all): "archivebox"
        case .mail(.safeMail): TriageBand.safe.symbol
        case .mail(.suspiciousMail): TriageBand.suspicious.symbol
        case .mail(.scamMail): TriageBand.scam.symbol
        case let .mail(.smartTag(tag)): tag.symbol
        case .mail(.review): "text.magnifyingglass"
        case .mail(.flagged): "flag"
        case .mail(.drafts): "doc"
        case .mail(.outbox): "paperplane"
        case .mail(.folder): "folder"
        case .citedMessage, .ruleExample, .notificationMessage: "envelope.open"
        case .chat: "bubble.left.and.text.bubble.right"
        case .rules: "arrow.triangle.branch"
        case .activity: "clock.arrow.circlepath"
        }
    }
}

extension MailSmartTag {
    var symbol: String {
        switch self {
        case .newsletter: "newspaper"
        case .important: "star"
        case .shopping: "bag"
        case .delivery: "shippingbox"
        }
    }
}

func abbreviatedAnalysisRevision(_ revision: String) -> String {
    guard let separator = revision.lastIndex(of: "-") else { return revision }
    let digest = revision[revision.index(after: separator)...]
    guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else { return revision }
    return String(revision[...separator]) + digest.prefix(12) + "…"
}

extension Notification.Name {
    static let focusMailSearch = Notification.Name("Daymail.FocusSearch")
}
