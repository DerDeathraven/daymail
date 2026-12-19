import SwiftUI
import DaymailBridge

struct Workspace: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    @State private var selection: String?
    @State private var mailboxOpen: MailboxOpen?
    @State private var openFailure: String?
    @FocusState private var searchFocused: Bool
    @AppStorage("sidebar.moreMailboxes") private var moreMailboxes = false
    @AppStorage("sidebar.smartTags") private var smartTags = false
    @AppStorage("sidebar.tools") private var tools = false
    @AppStorage("sidebar.openAccounts") private var openAccounts = ""

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: Binding(get: { desk.location }, set: { destination in
                    guard destination != desk.location else { return }
                    if case .mail(let scope) = destination, destination.isInbox { desk.openInbox(scope) }
                    else { desk.location = destination }
                })) {
                    Section {
                        inboxRow(.inbox, name: "All Inboxes", symbol: "tray.full",
                                 count: client.state.unreadTodayByAccount.values.reduce(0, +))
                            .tag(Destination.mail(.inbox))
                        ForEach(client.state.accounts) { account in accountRows(account) }
                        navigationRow(.mail(.attention))
                    } header: {
                        HStack {
                            Text("Inboxes")
                            Spacer()
                            Text("Unread today").textCase(nil)
                        }
                    }
                    Section {
                        sidebarGroup("More Mailboxes", expanded: $moreMailboxes) {
                            ForEach([Destination.mail(.review), .mail(.flagged), .mail(.annoyance), .mail(.drafts), .mail(.outbox)]
                                    + Destination.riskFilters, id: \.self) { navigationRow($0) }
                        }
                        sidebarGroup("Smart Tags", expanded: $smartTags) {
                            ForEach(MailSmartTag.allCases, id: \.self) { navigationRow(.mail(.smartTag($0))) }
                        }
                        sidebarGroup("Tools", expanded: $tools) {
                            ForEach([Destination.rules, .chat, .activity], id: \.self) { navigationRow($0) }
                            Menu {
                                Button("Use Apple Mail Accounts…") { desk.sheet = .appleMailAccounts }
                                Button("Add IMAP Account…") { desk.sheet = .account(AccountSettings()) }
                            } label: { Label("Add Account", systemImage: "plus") }
                                .menuStyle(.borderlessButton)
                        }
                    }
                }
                .listStyle(.sidebar)
                .font(.system(size: 15))
                .environment(\.defaultMinListRowHeight, 30)
                Divider()
                if let id = desk.unsubscribeFeedbackMessageID,
                   let job = client.state.unsubscribeJobs.first(where: { $0.messageID == id }) {
                    HStack(alignment: .top, spacing: 4) {
                        Button {
                            desk.sheet = .annoyanceList(sender: nil)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(job.statusTitle).font(.caption.weight(.medium))
                                Text(verbatim: job.ruleValue).font(.caption).foregroundStyle(.secondary)
                            }.lineLimit(1)
                        }.buttonStyle(.plain)
                        .help("Show unsubscribe requests in your Annoyance List")
                        Spacer(minLength: 0)
                        Button { desk.unsubscribeFeedbackMessageID = nil } label: {
                            Label("Dismiss unsubscribe status", systemImage: "xmark")
                        }.labelStyle(.iconOnly).buttonStyle(.borderless).font(.caption)
                    }.padding(.horizontal, 12).padding(.vertical, 8)
                    Divider()
                }
                MailSyncFooter(client: client, manualCheckVisible: desk.manualCheckVisible)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 238, max: 300)
        } detail: {
            Group {
                if desk.starting {
                    ProgressView("Opening Daymail…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    switch desk.location {
                    case .mail(let scope):
                        if scope != .annoyance && client.state.accounts.isEmpty && client.state.messages.isEmpty {
                            ContentUnavailableView {
                                Label("Connect your first mailbox", systemImage: "tray.and.arrow.down")
                            } description: {
                                Text("Read and organize mail from the accounts already signed in on this Mac.")
                            } actions: {
                                Button("Use Apple Mail Accounts…") { desk.sheet = .appleMailAccounts }
                                    .buttonStyle(.borderedProminent).accessibilityIdentifier("onboarding.appleMail")
                                Button("Add IMAP Account…") { desk.sheet = .account(AccountSettings()) }
                                    .accessibilityIdentifier("onboarding.addAccount")
                                Button("Open Setup Guide…") { desk.sheet = .welcome }
                                    .accessibilityIdentifier("onboarding.welcome")
                            }
                        } else if scope == .drafts || scope == .outbox {
                            DraftList(isOutbox: scope == .outbox)
                        } else {
                            GeometryReader { available in
                                let listWidth = max(270, min(475, available.size.width - 366))
                                HSplitView {
                                    VStack(spacing: 0) {
                                        HStack {
                                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                                            TextField("Search \(desk.locationTitle)", text: $desk.search)
                                                .textFieldStyle(.plain).focused($searchFocused)
                                                .help("Search text, from:sender, after:YYYY-MM-DD, or before:YYYY-MM-DD")
                                            if !desk.search.isEmpty {
                                                Button { desk.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                                            }
                                        }.padding(11)
                                        MailListControls()
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 11).padding(.bottom, 8)
                                        if let remaining = remainingInboxHeaders(scope) {
                                            Text("Still importing · \(remaining.formatted()) headers left")
                                                .font(.callout).foregroundStyle(.secondary)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(.horizontal, 11).padding(.bottom, 6)
                                        }
                                        serverSearchLink(scope)
                                        Divider()
                                        MessageList(selection: $selection, scope: scope)
                                    }.frame(minWidth: 270, idealWidth: min(355, listWidth), maxWidth: listWidth)
                                    mailboxReader
                                        .frame(minWidth: 365, maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                        }
                    case .chat: MailChat(open: { id in desk.location = .citedMessage(id) })
                    case .citedMessage(let id), .ruleExample(let id):
                        SourceMessageReader(id: id, fromRules: desk.location == .ruleExample(id)).id(desk.location)
                    case .notificationMessage(let id):
                        NotificationDestination(id: id).id(id)
                    case .rules: RulesView()
                    case .activity: ActivityView()
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let status = desk.contextCopyStatus {
                    Group {
                        switch status {
                        case .preparing:
                            ProgressView("Preparing AI context…").controlSize(.small)
                        case .copied:
                            Label("AI context copied as Markdown", systemImage: "checkmark")
                                .task {
                                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                                    desk.contextCopyStatus = nil
                                }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 16)
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle(desk.locationTitle)
            .toolbar {
                ToolbarItemGroup {
                    if desk.location == .mail(.annoyance) {
                        Button("Manage Senders…", systemImage: "person.2") { desk.sheet = .annoyanceList(sender: nil) }
                            .labelStyle(.titleAndIcon)
                            .help("Manage Annoyance List senders and company domains")
                            .accessibilityIdentifier("annoyance.manage")
                    }
                    Button { Task { await desk.sync() } } label: { Label("Get Mail", systemImage: "arrow.triangle.2.circlepath") }
                        .disabled(desk.syncing || client.state.accounts.isEmpty).help("Get Mail")
                    Button { desk.compose() } label: { Label("New Message", systemImage: "square.and.pencil") }
                        .help("New Message (⌘N)")
                }
            }
        }
        .task {
            if desk.starting {
                await desk.run(.start)
                desk.starting = false
                if client.state.shouldShowWelcome, desk.failure == nil, desk.sheet == nil,
                   !desk.location.isNotificationMessage {
                    desk.sheet = .welcome
                }
                await desk.refreshList()
            }
        }
        .task(id: searchKey) {
            guard !desk.starting else { return }
            if selection == nil, mailboxOpen != nil { requestOpen(nil) }
            if !desk.search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(210)) } catch { return }
            }
            let previousSelection = selection
            await desk.refreshList()
            // A new filter can expose a different matching member of the same selected row.
            guard !Task.isCancelled, selection == previousSelection,
                  let row = selectedMailboxRow, mailboxOpen?.id != row.id else { return }
            requestOpen(row)
        }
        .onChange(of: selection) { _, _ in
            if selection == nil, readingFilteredMessage { return }
            let row = selectedMailboxRow
            if mailboxOpen?.id != row?.id { requestOpen(row) }
        }
        .task(id: mailboxOpen) {
            guard let request = mailboxOpen else { return }
            do {
                try Task.checkCancellation()
                try await client.perform(.open(request.id))
                if !Task.isCancelled, mailboxOpen == request, client.state.selected?.id != request.id {
                    openFailure = "This message is no longer available."
                }
            } catch {
                guard !Task.isCancelled, mailboxOpen == request, !(error is CancellationError) else { return }
                openFailure = error.localizedDescription
            }
        }
        .onChange(of: desk.location) { old, new in
            if !old.isGlobalMailView || !new.isGlobalMailView {
                desk.search = ""
                selection = nil
            }
        }
        .onChange(of: readingFilteredMessage) { _, filtered in
            // The same conversation may now represent another unread reply.
            if filtered { selection = nil }
        }
        .onChange(of: selectedMailboxRow == nil) { _, isMissing in
            if isMissing, selection != nil {
                selection = client.state.messages.first { $0.id == client.state.selected?.id }?.listSelectionID
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusMailSearch)) { _ in
            if case .mail = desk.location {} else { desk.location = .mail(.inbox) }
            Task { @MainActor in searchFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange),
                   NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))) { _ in
            Task {
                do { try await client.refreshMailboxDay() }
                catch { desk.failure = error.localizedDescription }
            }
        }
        .sheet(item: $desk.sheet) { item in
            switch item {
            case .welcome: WelcomeGuide()
            case .compose(let draft): Composer(draft: draft)
            case .account(let account): AccountEditor(settings: account)
            case .appleMailAccounts: AppleMailAccountPicker()
            case .folder(let id): NewFolderForm(accountID: id)
            case let .rule(rule, review): RuleEditor(rule: rule, reviewingSuggestion: review)
            case .correct(let message): CorrectionForm(message: message)
            case .annoyanceList(let sender): AnnoyanceListEditor(sender: sender)
            }
        }
        .alert("Daymail", isPresented: Binding(get: { desk.failure != nil }, set: { if !$0 { desk.failure = nil } })) {
            Button("OK") { desk.failure = nil }
        } message: { Text(desk.failure ?? "") }
    }

    @ViewBuilder private func sidebarGroup<Content: View>(_ title: LocalizedStringKey, expanded: Binding<Bool>,
                                                          @ViewBuilder content: () -> Content) -> some View {
        Button {
            expanded.wrappedValue.toggle()
        } label: {
            HStack {
                Text(title).font(.body.weight(.medium))
                Spacer()
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityValue(expanded.wrappedValue ? "Expanded" : "Collapsed")
        if expanded.wrappedValue { content().padding(.leading, 8) }
    }

    private func navigationRow(_ item: Destination) -> some View {
        Label {
            Text(item.title)
        } icon: {
            Image(systemName: item.symbol).foregroundStyle(item.riskBand?.tint ?? Color.accentColor)
        }.tag(item)
    }

    private func inboxRow(_ scope: MailScope, name: String, symbol: String, count: Int) -> some View {
        HStack(spacing: 4) {
            Button {
                desk.openInbox(scope)
            } label: {
                Label(name, systemImage: symbol).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if count > 0 {
                Button {
                    desk.openInbox(scope, unreadOnly: true)
                } label: {
                    Text(count, format: .number).font(.callout.monospacedDigit().weight(.medium))
                        .padding(.horizontal, 7).frame(minWidth: 28, minHeight: 24)
                        .background(.quaternary, in: Capsule())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(name), \(count) unread today")
                .help("Show unread messages from today in " + name)
            }
        }
    }

    @ViewBuilder private func accountRows(_ account: AccountMailbox) -> some View {
        let name = account.settings.name.isEmpty ? account.settings.address : account.settings.name
        let opened = Set(openAccounts.split(separator: " ").map(String.init))
        let expanded = opened.contains(account.id)
        HStack(spacing: 5) {
            Button {
                var next = opened
                if expanded { next.remove(account.id) } else { next.insert(account.id) }
                openAccounts = next.sorted().joined(separator: " ")
            } label: {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 17, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(expanded ? "Hide folders for " + name : "Show folders for " + name)
            inboxRow(.accountInbox(accountID: account.id), name: name, symbol: "tray",
                     count: client.state.unreadTodayByAccount[account.id, default: 0])
        }
        .tag(Destination.mail(.accountInbox(accountID: account.id)))
        .accessibilityIdentifier("inbox.account." + account.id)
        .help(account.settings.address)
        .contextMenu { Button("Account Settings…") { desk.sheet = .account(account.settings) } }
        if expanded {
            ForEach(account.folders, id: \.self) { path in
                Label(path, systemImage: "folder").padding(.leading, 20)
                    .tag(Destination.mail(.folder(accountID: account.id, path: path)))
            }
            Button("New Folder…", systemImage: "folder.badge.plus") { desk.sheet = .folder(account.id) }
                .buttonStyle(.plain).padding(.leading, 20)
        }
    }

    private func remainingInboxHeaders(_ scope: MailScope) -> Int? {
        let accounts: [AccountMailbox]
        switch scope {
        case .inbox: accounts = client.state.accounts
        case .accountInbox(let id): accounts = client.state.accounts.filter { $0.id == id }
        default: return nil
        }
        let count = accounts.reduce(0) { $0 + (client.state.accountSync[$1.id]?.remainingInboxHeaders ?? 0) }
        return count > 0 ? count : nil
    }

    @ViewBuilder private func serverSearchLink(_ scope: MailScope) -> some View {
        let terms = desk.search.split(whereSeparator: \.isWhitespace)
        if supportsServerSearch(scope), !terms.isEmpty,
           !terms.contains(where: { $0.hasPrefix("from:") || $0.hasPrefix("after:") || $0.hasPrefix("before:") }) {
            Button("Search connected mailboxes", systemImage: "magnifyingglass") {
                let requested = searchKey
                Task {
                    await desk.refreshList()
                    if requested == searchKey { await desk.run(.searchServer) }
                }
            }
            .buttonStyle(.link)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.bottom, 8)
            if let note = client.state.connectedSearchNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
        }
    }

    private func supportsServerSearch(_ scope: MailScope) -> Bool {
        switch scope {
        case .all, .inbox, .accountInbox, .folder, .safeMail, .suspiciousMail, .scamMail: true
        default: false
        }
    }

    private struct SearchKey: Equatable {
        let location: Destination
        let query: String
        let risk: TriageBand?
        let sort: MailListSort
        let unreadToday: Bool
    }

    private var searchKey: SearchKey {
        SearchKey(location: desk.location, query: desk.search, risk: desk.activeRisk, sort: desk.sortOrder, unreadToday: desk.unreadToday)
    }

    private var selectedMailboxRow: MessageItem? {
        guard case .mail(let scope) = desk.location, let selection else { return nil }
        return client.state.messages.first { $0.listSelectionID == selection && $0.isAnnoyanceHeld == (scope == .annoyance) }
    }

    // Keep the open email readable after it leaves Unread today, until the
    // user chooses another message or changes the mailbox or filter.
    private var readingFilteredMessage: Bool {
        guard desk.unreadToday, let request = mailboxOpen, request.search == searchKey,
              selection == nil || selection == request.listID,
              let selected = client.state.selected, selected.id == request.id, !selected.isAnnoyanceHeld
        else { return false }
        return selectedMailboxRow?.id != selected.id && (selected.isRead || selection == nil)
    }

    @ViewBuilder private var mailboxReader: some View {
        if let row = readingFilteredMessage ? client.state.selected : selectedMailboxRow {
            if let selected = client.state.selected, selected.isAnnoyanceHeld == row.isAnnoyanceHeld,
               selected.id == (mailboxOpen?.id ?? row.id),
               selected.id == row.id || selected.listSelectionID == row.listSelectionID {
                Reader(message: selected)
            } else if let openFailure, mailboxOpen?.listID == row.listSelectionID {
                ContentUnavailableView {
                    Label("Message unavailable", systemImage: "envelope")
                } description: {
                    Text(verbatim: openFailure)
                } actions: {
                    Button("Retry") { requestOpen(row) }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if mailboxOpen?.listID != row.listSelectionID || mailboxOpen?.id == row.id {
                        Text(verbatim: row.subject.isEmpty ? "(No subject)" : row.subject)
                            .font(.title2.weight(.semibold))
                        Text(verbatim: row.readerSender).font(.headline)
                        if row.hasRiskWarning {
                            Label(row.riskLabel, systemImage: row.riskBand?.symbol ?? "exclamationmark.triangle")
                            Text(verbatim: row.senderDomain ?? String(localized: "Sender domain unavailable"))
                        } else if !row.snippet.isEmpty {
                            Text(verbatim: row.snippet).lineLimit(4)
                        }
                    }
                    ProgressView("Loading message…").controlSize(.small)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } else {
            ContentUnavailableView("Select a message", systemImage: "envelope.open")
        }
    }

    private struct MailboxOpen: Equatable {
        let id: String
        let listID: String
        let search: SearchKey
        let attempt = UUID()
    }

    private func requestOpen(_ row: MessageItem?) {
        openFailure = nil
        mailboxOpen = row.map { MailboxOpen(id: $0.id, listID: $0.listSelectionID, search: searchKey) }
    }
}

private struct SourceMessageReader: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    @State private var failure: String?
    let id: String
    let fromRules: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(fromRules ? "Back to Filing Rules" : "Back to Ask Mail", systemImage: "chevron.left") {
                desk.location = fromRules ? .rules : .chat
            }.buttonStyle(.link).padding()
            Divider()
            if let message = client.state.selected, message.id == id {
                Reader(message: message)
            } else if let failure {
                ContentUnavailableView("Message unavailable", systemImage: "envelope", description: Text(failure))
            } else {
                ProgressView("Opening source message…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            do {
                if fromRules { try await client.perform(.list(.inbox, query: "", more: false)) }
                try Task.checkCancellation()
                try await client.perform(.open(id))
                if client.state.selected?.id != id { failure = "This message is no longer available here." }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

private struct NotificationDestination: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    let id: String
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button("Back to " + desk.notificationReturnLocation.title, systemImage: "chevron.left") {
                desk.location = desk.notificationReturnLocation
            }.buttonStyle(.link).padding()
            Divider()
            if id == NotificationSample.id {
                VStack(alignment: .leading, spacing: 12) {
                    Text(NotificationSample.message.subject).font(.title2.weight(.semibold))
                        .accessibilityIdentifier("notification.fullSubject")
                    Text(NotificationSample.message.sender).font(.headline)
                    Label(NotificationSample.message.riskLabel, systemImage: TriageBand.safe.symbol)
                    Divider()
                    Text(NotificationSample.message.body)
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if loaded, let message = client.state.selected, message.id == id {
                Reader(message: message)
            } else if loaded || error != nil {
                ContentUnavailableView("Message unavailable", systemImage: "envelope",
                                       description: Text(error ?? "This message is no longer available."))
            } else {
                ProgressView("Opening message…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.task(id: id) {
            guard id != NotificationSample.id else { return }
            do {
                try await client.openNotificationMessage(id)
                try Task.checkCancellation()
                loaded = true
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }
}

private extension MessageItem {
    var listSelectionID: String { conversationID.isEmpty ? id : conversationID }
}

enum MailSyncIndicator: Equatable {
    case idle, checking, issue

    init(state: ClientState, manualCheckVisible: Bool) {
        if state.syncFailure != nil || state.accountSync.values.contains(where: { $0.issue != nil }) {
            self = .issue
        } else {
            self = manualCheckVisible ? .checking : .idle
        }
    }

    var title: String {
        switch self {
        case .idle: "Mail Sync"
        case .checking: "Checking mail…"
        case .issue: "Sync issue"
        }
    }
}

struct MailSyncFooter: View {
    let client: MailClient
    private let indicator: MailSyncIndicator
    private let canShowDetails: Bool
    @State private var showingDetails = false

    init(client: MailClient, manualCheckVisible: Bool) {
        self.client = client
        let state = client.state
        indicator = MailSyncIndicator(state: state, manualCheckVisible: manualCheckVisible)
        canShowDetails = !state.accounts.isEmpty || state.syncFailure != nil || !state.status.isEmpty
    }

    var body: some View {
        HStack(spacing: 8) {
            Button { showingDetails.toggle() } label: {
                HStack(spacing: 7) {
                    Image(systemName: indicator == .issue ? "exclamationmark.triangle" : "tray.and.arrow.down")
                        .foregroundStyle(indicator == .issue ? Color.orange : .secondary)
                    Text(indicator.title).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.caption2)
                }.font(.caption).foregroundStyle(.secondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canShowDetails)
            .help("Show sync status for each account")
            .accessibilityLabel("Mail sync status")
            .accessibilityValue(indicator.title)
            .popover(isPresented: $showingDetails) { MailSyncDetails(client: client) }
            SettingsLink { Image(systemName: "gearshape") }.buttonStyle(.borderless).help("Settings")
        }.padding(12)
    }
}

struct MailSyncDetails: View {
    @ObservedObject var client: MailClient

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mail Sync").font(.headline)
            if let progress = client.state.syncProgress {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(progress)
                }.font(.callout)
            }
            if let failure = client.state.syncFailure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            let status = client.state.status
            if !status.isEmpty, status != client.state.syncFailure,
               !client.state.accountSync.values.contains(where: { $0.issue == status }) {
                Text(status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ViewThatFits(in: .vertical) {
                accounts
                ScrollView { accounts }
            }
        }
        .padding(16)
        .frame(width: 320)
        .frame(maxHeight: 420)
    }

    private var accounts: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(client.state.accounts) { account in
                let sync = client.state.accountSync[account.id] ?? AccountSyncStatus()
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.settings.name.isEmpty ? account.settings.address : account.settings.name)
                        .font(.subheadline.weight(.semibold))
                    if !account.settings.name.isEmpty && client.state.accounts.contains(where: {
                        $0.id != account.id && $0.settings.name == account.settings.name
                    }) {
                        Text(account.settings.address).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(sync.inboxCheckSummary).font(.caption).foregroundStyle(.secondary)
                    if let remaining = sync.headerImportSummary {
                        Text(remaining).font(.caption).foregroundStyle(.secondary)
                    }
                    if let issue = sync.issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }.accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension AccountSyncStatus {
    var headerImportSummary: String? {
        guard let count = remainingInboxHeaders, count > 0 else { return nil }
        return count == 1 ? "1 header left to import" : count.formatted() + " headers left to import"
    }

    var inboxCheckSummary: String {
        guard let lastInboxCheck else {
            return issue == nil ? "Waiting for first inbox check" : "No successful inbox check yet"
        }
        return "Inbox checked " + lastInboxCheck.formatted(date: .abbreviated, time: .shortened)
    }
}

struct MailListControls: View {
    @EnvironmentObject private var desk: Desk

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { unreadToggle; menus }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 6) {
                unreadToggle
                HStack(spacing: 8) { menus }
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    @ViewBuilder private var unreadToggle: some View {
        if desk.location.isInbox {
            Toggle(isOn: $desk.unreadToday) {
                Label("Unread today", systemImage: desk.unreadToday ? "checkmark.circle.fill" : "envelope.badge")
                    .font(.callout.weight(.medium))
            }.toggleStyle(.button).buttonStyle(.bordered)
                .accessibilityIdentifier("inbox.unreadToday")
        }
    }

    @ViewBuilder private var menus: some View {
        let riskName = desk.activeRisk?.filterTitle ?? "All risks"
        Menu {
            Picker("Risk", selection: $desk.activeRisk) {
                Text("All risks").tag(nil as TriageBand?)
                ForEach(Destination.riskFilters.compactMap(\.riskBand), id: \.self) { band in
                    Label(band.filterTitle, systemImage: band.symbol).tag(Optional(band))
                }
            }
            .pickerStyle(.inline)
        } label: {
            menuLabel(riskName, symbol: desk.activeRisk?.symbol ?? "line.3.horizontal.decrease")
        }
        .help("Filter by risk · " + riskName)
        .accessibilityLabel("Filter by risk").accessibilityValue(riskName)
        .accessibilityIdentifier("inbox.risk")

        Menu {
            Picker("Sort", selection: $desk.sortOrder) {
                ForEach(MailListSort.allCases, id: \.self) { sort in
                    Text(sort.title).tag(sort)
                }
            }
            .pickerStyle(.inline)
        } label: {
            menuLabel(desk.sortOrder.title, symbol: "arrow.up.arrow.down")
        }
        .help("Sort messages · " + desk.sortOrder.title)
        .accessibilityLabel("Sort messages").accessibilityValue(desk.sortOrder.title)
        .accessibilityIdentifier("inbox.sort")
    }

    private func menuLabel(_ name: String, symbol: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(name)
            Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(.secondary)
        }
        .font(.callout).foregroundStyle(.primary).lineLimit(1)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
    }
}

private extension TriageBand {
    var filterTitle: String {
        switch self {
        case .safe: "Safe"
        case .suspicious: "Suspicious"
        case .scam: "Obvious Scam"
        }
    }
}

private extension MailListSort {
    var title: String {
        switch self {
        case .newest: "Newest first"
        case .oldest: "Oldest first"
        case .importantFirst: "Important first"
        }
    }
}

struct MessageListSection: Identifiable {
    enum ID: Hashable {
        case day(Date), important, other
    }
    let id: ID
    var messages: [MessageItem]

    var title: String {
        switch id {
        case .important: return String(localized: "Important")
        case .other: return String(localized: "Other mail")
        case .day(let date):
            let calendar = Calendar.autoupdatingCurrent
            if calendar.isDateInToday(date) { return String(localized: "Today") }
            if calendar.isDateInYesterday(date) { return String(localized: "Yesterday") }
            if calendar.isDate(date, equalTo: .now, toGranularity: .year) {
                return date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
            }
            return date.formatted(date: .abbreviated, time: .omitted)
        }
    }

    /// The repository has already sorted all matches before pagination.
    static func groups(_ messages: [MessageItem], sort: MailListSort,
                       calendar: Calendar = .autoupdatingCurrent) -> [Self] {
        if sort == .importantFirst {
            let priorities = Dictionary(grouping: messages, by: \.isPriorityForList)
            return [true, false].compactMap { important in
                priorities[important].map { Self(id: important ? .important : .other, messages: $0) }
            }
        }
        let days = Dictionary(grouping: messages) { calendar.startOfDay(for: $0.date) }
        return days.sorted { sort == .newest ? $0.key > $1.key : $0.key < $1.key }
            .map { Self(id: .day($0.key), messages: $0.value) }
    }
}

struct MessageList: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    @Binding var selection: String?
    let scope: MailScope

    var body: some View {
        if client.state.messages.isEmpty {
            let empty = emptyState
            ContentUnavailableView {
                Label(empty.0, systemImage: empty.1)
            } description: {
                Text(empty.2)
            } actions: {
                if client.state.hasMore {
                    loadMoreButton
                }
                if desk.unreadToday { Button("Show full inbox") { desk.openInbox(scope) } }
                if desk.activeRisk != nil {
                    Button("Show all risks") { desk.activeRisk = nil }
                }
                if !desk.search.isEmpty {
                    Button("Clear search") { desk.search = "" }
                } else if scope == .attention && desk.activeRisk == nil {
                    Button("Show All Inboxes") { desk.location = .mail(.inbox) }
                } else if scope == .annoyance && client.state.annoyanceRules.isEmpty && desk.activeRisk == nil {
                    Button("Add a Sender…") { desk.sheet = .annoyanceList(sender: nil) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            MailboxConversationList(messages: client.state.messages, sort: desk.sortOrder, hasMore: client.state.hasMore,
                                    today: Calendar.autoupdatingCurrent.startOfDay(for: .now), desk: desk, selection: $selection)
        }
    }

    private var loadMoreButton: some View {
        Button("Load More Conversations") { Task { await desk.refreshList(more: true) } }
    }

    private var emptyState: (String, String, String) {
        if desk.unreadToday && desk.search.isEmpty && desk.activeRisk == nil {
            return ("No unread mail today", "envelope.open", "Show the full inbox to see earlier or already-read mail.")
        }
        if !desk.search.isEmpty { return ("No matches", "magnifyingglass", "Try another search in this mailbox.") }
        if let risk = desk.activeRisk, !desk.location.isGlobalMailView {
            return ("No matching messages", risk.symbol, "No messages in this mailbox match the selected risk.")
        }
        switch scope {
        case .annoyance:
            if client.state.annoyanceRules.isEmpty {
                return ("No senders listed", "bell.slash", "Hold mail from a sender or company. Important messages still reach your inbox.")
            }
            return ("No held mail", "bell.slash", "Mail from listed senders appears here. Important messages go to your inbox.")
        case .attention: return ("Nothing marked for attention", "sun.max", "Messages appear here when triage flags them for you.")
        case .review: return ("Review is clear", "checkmark.circle", "Uncertain results appear here for a second look.")
        case .safeMail: return ("No mail assessed as safe", TriageBand.safe.symbol, "Messages appear here when triage completes without warning signs.")
        case .suspiciousMail: return ("No suspicious mail", TriageBand.suspicious.symbol, "Messages with suspicious signals or suspected spam appear here.")
        case .scamMail: return ("No obvious scams", TriageBand.scam.symbol, "Messages with strong evidence of fraud appear here.")
        case .smartTag(let tag): return ("No mail tagged " + tag.title, tag.symbol, "Daymail looks for this tag in ordinary mail across your accounts.")
        default: return ("No messages", "tray", "Get mail to check this mailbox.")
        }
    }
}

/// Mailbox rows depend on the displayed page. Background progress and reader changes need no regrouping.
private struct MailboxConversationList: View {
    let messages: [MessageItem]
    let sort: MailListSort
    let hasMore: Bool
    let today: Date
    let desk: Desk
    @Binding var selection: String?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        List(selection: $selection) {
            ForEach(MessageListSection.groups(messages, sort: sort)) { group in
                Section(group.title) {
                    ForEach(group.messages, id: \.listSelectionID) { message in
                        row(message)
                    }
                }
            }
            if hasMore {
                Button("Load More Conversations") { Task { await desk.refreshList(more: true) } }
            }
        }.listStyle(.inset)
    }

    private func row(_ message: MessageItem) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(spacing: 2) {
                MailRiskIcon(message: message)
                ForEach(message.displayedSmartTags, id: \.self) { tag in
                    Label(tag.title, systemImage: tag.symbol)
                        .labelStyle(.iconOnly)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .accessibilityLabel("Smart tag: \(tag.title)")
                        .help(tag.title)
                }
            }
            .frame(width: 15)
            .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(verbatim: message.readerSender)
                        .font(.system(size: 16, weight: message.isRead ? .regular : .semibold)).lineLimit(1).help(message.senderAddress)
                    Spacer(minLength: 3)
                    if !message.isRead {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                            .accessibilityLabel("Unread")
                    }
                    Text(timestamp(message.date)).font(.callout).foregroundStyle(.secondary).fixedSize()
                        .accessibilityLabel(message.date.formatted(date: .complete, time: .shortened))
                }
                HStack(spacing: 4) {
                    Text(message.subject.isEmpty ? "(No subject)" : message.subject)
                        .font(.system(size: 15, weight: .medium)).lineLimit(1)
                    if message.conversationCount > 1 {
                        Text("\(message.conversationCount)")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .padding(.horizontal, 5)
                            .background(.quaternary, in: Capsule())
                            .accessibilityLabel("\(message.conversationCount) messages in conversation")
                            .help("\(message.conversationCount) messages in conversation")
                    }
                    if message.isFlagged {
                        Image(systemName: "flag.fill").foregroundStyle(.orange).font(.caption2)
                            .accessibilityLabel("Flagged")
                    }
                }
                if message.hasRiskWarning {
                    let domain = message.senderDomain
                    Text(verbatim: domain ?? String(localized: "Sender domain unavailable"))
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .accessibilityLabel(domain.map { "Sender domain: " + $0 } ?? "Sender domain unavailable")
                        .help(message.senderAddress)
                } else {
                    // An empty Text measures shorter than a body line, even with reservesSpace.
                    Text(verbatim: message.snippet.isEmpty ? " " : message.snippet)
                        .font(.body).foregroundStyle(.secondary).lineLimit(1)
                        .accessibilityHidden(message.snippet.isEmpty)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 7).padding(.vertical, 7)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill((message.riskBand?.tint ?? .secondary).opacity(contrast == .increased ? 1 : 0.8))
                .frame(width: contrast == .increased ? 3 : 2)
                .padding(.vertical, 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .tag(message.listSelectionID)
        .contextMenu {
            CopyAIContextButton(message: message)
            Divider()
            Button(message.isRead ? "Mark as Unread" : "Mark as Read") { Task { await desk.run(.read(message.id, !message.isRead)) } }
            Button(message.isFlagged ? "Remove Flag" : "Flag") { Task { await desk.run(.flag(message.id, !message.isFlagged)) } }
            Divider()
            AnnoyanceSenderButton(message: message)
        }
    }

    private func timestamp(_ date: Date) -> String {
        if sort == .importantFirst && !Calendar.autoupdatingCurrent.isDate(date, inSameDayAs: today) {
            return date.formatted(date: .abbreviated, time: .omitted)
        }
        return date.formatted(date: .omitted, time: .shortened)
    }
}

struct DraftList: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    let isOutbox: Bool
    @State private var returnItem: ComposeDraft?

    var body: some View {
        let items = isOutbox ? client.state.outbox : client.state.drafts
        let remoteDrafts = isOutbox ? [] : client.state.serverDrafts
        if items.isEmpty && remoteDrafts.isEmpty {
            ContentUnavailableView(isOutbox ? "Outbox is empty" : "No drafts", systemImage: isOutbox ? "paperplane" : "doc")
        } else {
            List {
                ForEach(items) { item in HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.subject.isEmpty ? "(No subject)" : item.subject).font(.headline)
                        Text(item.to.isEmpty ? "No recipients" : item.to).foregroundStyle(.secondary)
                        if !item.body.isEmpty { Text(item.body).lineLimit(1).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if isOutbox {
                        Text(client.state.outboxStatus[item.id] ?? "Queued").font(.caption).foregroundStyle(.secondary)
                        Button("Return to Drafts…") { returnItem = item }
                    } else {
                        Button("Edit") { Task { await desk.editServerDraft(item.id) } }
                        Button(role: .destructive) { Task { await desk.run(.discardDraft(item.id)) } } label: { Image(systemName: "trash") }
                            .help("Discard draft")
                    }
                }.padding(.vertical, 6) }
                if !remoteDrafts.isEmpty {
                    Section("On the mail server") {
                        ForEach(remoteDrafts) { item in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(item.subject.isEmpty ? "(No subject)" : item.subject).font(.headline)
                                    Text(item.recipients).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Edit") { Task { await desk.editServerDraft(item.id) } }
                            }.padding(.vertical, 6)
                        }
                    }
                }
            }.confirmationDialog("Return this message to Drafts?", isPresented: Binding(get: { returnItem != nil }, set: { if !$0 { returnItem = nil } }), presenting: returnItem) { item in
                Button("Return to Drafts") { Task { await desk.run(.returnToDraft(item.id)) } }
            } message: { _ in Text("If delivery is uncertain, check your Sent folder and confirm with the recipient before sending again.") }
        }
    }
}
