import SwiftUI
import QuickLook
import DaymailBridge

struct Reader: View {
    @EnvironmentObject private var client: MailClient
    let message: MessageItem

    var body: some View {
        let messages = client.state.conversation
        let members = messages.contains { $0.id == message.id } ? messages : [message]
        ConversationReader(anchor: message, messages: members) { id in
            try await client.conversationMessage(id, anchorID: message.id)
        }.id(message.id)
    }
}

struct ConversationReader: View {
    @EnvironmentObject private var client: MailClient
    let anchor: MessageItem
    let messages: [MessageItem]
    let loadMessage: @MainActor (String) async throws -> MessageItem
    @State private var activeID: String?
    @State private var requestedID: String?
    @State private var showingMap = false
    @State private var tab: InspectorTab
    @State private var authenticatedTurns: [String: String] = [:]

    private enum InspectorTab { case conversation, profile }

    init(anchor: MessageItem, messages: [MessageItem],
         loadMessage: @escaping @MainActor (String) async throws -> MessageItem) {
        self.anchor = anchor
        self.messages = messages
        self.loadMessage = loadMessage
        _activeID = State(initialValue: anchor.id)
        _requestedID = State(initialValue: anchor.id)
        _tab = State(initialValue: messages.count == 1 ? .profile : .conversation)
    }

    var body: some View {
        GeometryReader { available in
            let compact = available.size.width < 600
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if compact {
                        HStack {
                            Text(messages.count == 1 ? "Message" : "Conversation").font(.headline)
                            Spacer()
                            Button {
                                showingMap = true
                            } label: {
                                if tab == .profile {
                                    Label("Profile", systemImage: "person.crop.rectangle")
                                } else {
                                    Label("Message \(currentIndex + 1) of \(messages.count)", systemImage: "list.number")
                                }
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(tab == .profile ? "Open profile" : "Conversation map, message \(currentIndex + 1) of \(messages.count)")
                            .accessibilityIdentifier("conversation.compactMap")
                            .popover(isPresented: $showingMap, arrowEdge: .bottom) {
                                inspector.frame(width: 284, height: 390)
                            }
                        }.padding(.horizontal, 16).padding(.vertical, 9)
                        Divider()
                    }
                    if messages.count == 1 {
                        MessagePresentation(message: anchor, inConversation: false, isCurrent: true, showsSummary: true)
                    } else {
                        timeline.onPreferenceChange(AuthenticatedTurn.self) { authenticatedTurns = $0 }
                    }
                }
                if !compact {
                    Divider()
                    inspector.frame(width: tab == .profile ? min(300, max(220, available.size.width * 0.32)) : 178)
                }
            }
        }
        .background(.background)
    }

    private var timeline: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(messages.enumerated(), id: \.element.id) { index, item in
                            ConversationCard(item: item, anchor: anchor, index: index,
                                             isCurrent: (requestedID ?? activeID ?? anchor.id) == item.id,
                                             loadMessage: loadMessage)
                                .frame(minHeight: index == messages.count - 1 ? viewport.size.height : nil,
                                       alignment: .topLeading)
                                .background {
                                    if item.id == requestedID {
                                        GeometryReader { geometry in
                                            Color.clear.preference(key: RequestedCardOffset.self,
                                                value: geometry.frame(in: .named("conversation.viewport")).minY)
                                        }
                                    }
                                }
                                .id(item.id)
                        }
                    }.scrollTargetLayout()
                }
                .coordinateSpace(name: "conversation.viewport")
                .scrollPosition(id: $activeID, anchor: .top)
                .onChange(of: requestedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
                // Cached HTML and newly fetched bodies can change the heights above a jump.
                .onPreferenceChange(RequestedCardOffset.self) { offset in
                    if let id = requestedID, let offset, abs(offset) > 1 { proxy.scrollTo(id, anchor: .top) }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .tracking || phase == .interacting { requestedID = nil }
                }
            }
        }
    }

    private var currentIndex: Int {
        (requestedID ?? activeID).flatMap { id in messages.firstIndex { $0.id == id } } ?? 0
    }

    private var inspector: some View {
        VStack(spacing: 0) {
            Picker("Message sidebar", selection: $tab) {
                Text("Conversation").tag(InspectorTab.conversation)
                Text("Profile").tag(InspectorTab.profile)
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.small).padding(8)
            .accessibilityIdentifier("reader.inspectorTabs")
            Divider()
            switch tab {
            case .conversation:
                navigator
            case .profile:
                let active = messages[currentIndex]
                let message = active.id == anchor.id ? anchor : active
                let owner = client.state.accounts.first { $0.id == message.accountID }?.settings.address ?? ""
                SenderProfilePanel(accountID: message.accountID, addresses: message.profileAddresses(excluding: owner),
                                   message: message, authenticatedDomain: client.authenticatedDomain(for: message) ?? authenticatedTurns[message.id])
                    .id(message.id)
            }
        }
    }

    private var navigator: some View {
        ConversationMap(messages: messages, currentIndex: currentIndex) { id in
            showingMap = false
            requestedID = id
            activeID = id
        }
    }
}

private struct RequestedCardOffset: PreferenceKey {
    static var defaultValue: CGFloat? { nil }
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let offset = nextValue() { value = offset }
    }
}

private struct AuthenticatedTurn: PreferenceKey {
    static var defaultValue: [String: String] { [:] }
    static func reduce(value: inout [String: String], nextValue: () -> [String: String]) {
        value.merge(nextValue()) { _, current in current }
    }
}

private struct ConversationMap: View {
    let messages: [MessageItem]
    let currentIndex: Int
    var jump: (String) -> Void
    @FocusState private var focusedID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let sent = messages.filter(\.isConversationSent).count
            VStack(alignment: .leading, spacing: 4) {
                Text("\(messages.count) messages").font(.headline)
                Text("\(sent) sent · \(messages.count - sent) received")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(messages.enumerated(), id: \.element.id) { index, item in
                            let current = index == currentIndex
                            Button {
                                jump(item.id)
                            } label: {
                                HStack(alignment: .center, spacing: 7) {
                                    Text("\(index + 1)").font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(minWidth: 18)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Label(item.directionTitle, systemImage: item.directionSymbol)
                                            .font(.caption.weight(.semibold)).foregroundStyle(item.directionTint)
                                        Text(item.sender.isEmpty ? item.senderAddress : item.sender)
                                            .font(.caption).lineLimit(1)
                                        Text(item.date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 6)
                                .background(current ? Color.primary.opacity(0.10) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .focused($focusedID, equals: item.id)
                            .keyboardShortcut(index < 9 ? KeyboardShortcut(KeyEquivalent(Character(String(index + 1))),
                                                                          modifiers: [.command, .option]) : nil)
                            .accessibilityLabel("Message \(index + 1) of \(messages.count), \(item.directionTitle), \(item.sender), \(item.date.formatted())")
                            .accessibilityAddTraits(current ? .isSelected : [])
                            .accessibilityIdentifier("conversation.jump." + item.id)
                            .id(item.id)
                        }
                    }.padding(5)
                }
                .onChange(of: currentIndex, initial: true) { _, value in
                    guard messages.indices.contains(value) else { return }
                    proxy.scrollTo(messages[value].id)
                }
                .onKeyPress(.upArrow) { step(-1) }
                .onKeyPress(.downArrow) { step(1) }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func step(_ delta: Int) -> KeyPress.Result {
        let focusedIndex = messages.firstIndex { $0.id == focusedID } ?? currentIndex
        let next = focusedIndex + delta
        guard messages.indices.contains(next) else { return .ignored }
        focusedID = messages[next].id
        jump(messages[next].id)
        return .handled
    }
}

private struct ConversationCard: View {
    @EnvironmentObject private var client: MailClient
    let item: MessageItem
    let anchor: MessageItem
    let index: Int
    let isCurrent: Bool
    let loadMessage: @MainActor (String) async throws -> MessageItem
    @State private var hydrated: MessageItem?
    @State private var hydratedFor: MessageItem?
    @State private var contentHeight: CGFloat = 0
    @State private var failure: String?
    @State private var retry = 0
    @State private var lastAnchorAttempt = 0
    @State private var retryingAnchor = false

    private var displayed: MessageItem? {
        if item.id == anchor.id, anchor.bodyLoadError == nil { return anchor }
        return hydratedFor == item ? hydrated : nil
    }

    private var loadError: String? {
        failure ?? (item.id == anchor.id && !retryingAnchor ? anchor.bodyLoadError : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("\(index + 1)").font(.callout.monospacedDigit().weight(.semibold))
                Label(item.directionTitle, systemImage: item.directionSymbol)
                    .font(.callout.weight(.semibold))
            }
            .foregroundStyle(item.directionTint)
            .padding(.horizontal, 20).padding(.top, 14)
            .accessibilityElement(children: .combine)
            if let message = displayed {
                MessagePresentation(message: message, inConversation: true,
                                    isCurrent: isCurrent, showsSummary: item.id == anchor.id)
                    .preference(key: AuthenticatedTurn.self,
                                value: isCurrent ? client.authenticatedDomain(for: message).map { [item.id: $0] } ?? [:] : [:])
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    Text(item.sender.isEmpty ? item.senderAddress : item.sender).font(.headline)
                    Text(item.subject).lineLimit(2)
                    if let error = loadError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("Retry") { retry += 1 }
                            .controlSize(.small)
                            .accessibilityIdentifier("conversation.retry." + item.id)
                    } else {
                        ProgressView("Loading message…").controlSize(.small)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, minHeight: contentHeight, alignment: .topLeading)
            }
            Divider()
        }
        .task(id: LoadRequest(item: item, attempt: retry)) { await load() }
        .onDisappear {
            retryingAnchor = false
            if item.id != anchor.id {
                hydrated = nil
                hydratedFor = nil
            }
        }
    }

    private struct LoadRequest: Equatable {
        let item: MessageItem
        let attempt: Int
    }

    private func load() async {
        if item.id == anchor.id {
            guard anchor.bodyLoadError != nil, retry > lastAnchorAttempt else {
                retryingAnchor = false
                return
            }
            lastAnchorAttempt = retry
            retryingAnchor = true
        }
        failure = nil
        do {
            let message = try await loadMessage(item.id)
            try Task.checkCancellation()
            hydrated = message
            hydratedFor = item
            retryingAnchor = false
        } catch is CancellationError {
            guard !Task.isCancelled else { return }
            failure = "The conversation changed while this message was loading."
            retryingAnchor = false
        } catch {
            guard !Task.isCancelled else { return }
            hydrated = nil
            failure = error.localizedDescription
            retryingAnchor = false
        }
    }
}

private extension MessageItem {
    var directionTitle: String { isConversationSent ? "Sent" : "Received" }
    var directionSymbol: String { isConversationSent ? "arrow.up.right" : "arrow.down.left" }
    var directionTint: Color { isConversationSent ? .blue : .purple }
}

private struct MessagePresentation: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    let message: MessageItem
    let inConversation: Bool
    let isCurrent: Bool
    let showsSummary: Bool
    @State private var preview: URL?
    @State private var showingExplanation = false
    @State private var summarizing = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if inConversation {
                content.frame(maxWidth: .infinity)
            } else {
                ScrollView { content }.frame(maxWidth: .infinity)
            }
        }
        .background(.background)
        .quickLookPreview($preview)
    }

    private var toolbar: some View {
        HStack(spacing: 13) {
            if message.isServerDraft {
                Button("Edit Draft", systemImage: "square.and.pencil") { Task { await desk.editServerDraft(message.id) } }
                    .labelStyle(.titleAndIcon)
            }
            Button { desk.reply(to: message, mode: .reply) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                .keyboardShortcut(isCurrent ? KeyboardShortcut("r", modifiers: .command) : nil)
            Button { desk.reply(to: message, mode: .replyAll) } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
            Button { desk.reply(to: message, mode: .forward) } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
            Spacer()
            Button { Task { await desk.run(.flag(message.id, !message.isFlagged)) } } label: {
                Label(message.isFlagged ? "Remove Flag" : "Flag", systemImage: message.isFlagged ? "flag.fill" : "flag")
            }.foregroundStyle(message.isFlagged ? Color.orange : Color.primary)
            Menu {
                Button(message.isRead ? "Mark as Unread" : "Mark as Read") { Task { await desk.run(.read(message.id, !message.isRead)) } }
                Menu("Move to Folder") {
                    ForEach(client.state.accounts.first { $0.id == message.accountID }?.folders ?? [], id: \.self) { path in
                        Button(path) { Task { await desk.run(.move(message.id, folder: path)) } }.disabled(path == message.folder)
                    }
                }
                Button("Analyze Again") { Task { await desk.run(.retryAnalysis(message.id)) } }
                Button("Correct Triage…") { desk.sheet = .correct(message) }
                Button("Create Filing Rule…") { createRule() }
                Divider()
                AnnoyanceSenderButton(message: message)
            } label: { Label("Message Actions", systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless).padding(.horizontal, 20).padding(.vertical, 12)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                if let account = desk.account(message.accountID) {
                    Text([account.name.isEmpty ? account.address : account.name, message.folder].filter { !$0.isEmpty }.joined(separator: "  /  "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(message.subject.isEmpty ? "(No subject)" : message.subject)
                    .font(.system(size: 24, weight: .semibold)).textSelection(.enabled)
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "person.crop.circle.fill").font(.title).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.sender.isEmpty ? message.senderAddress : message.sender).font(.headline)
                        if !message.senderAddress.isEmpty { Text(message.senderAddress).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Text(message.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }.textSelection(.enabled)
                if !message.replyTo.isEmpty && message.replyTo.caseInsensitiveCompare(message.senderAddress) != .orderedSame {
                    Text("Reply to  " + message.replyTo).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !message.recipients.isEmpty { Text("To  " + message.recipients).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                if !message.cc.isEmpty { Text("Cc  " + message.cc).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            MessageAssessment(message: message, expanded: $showingExplanation, createRule: createRule)
            if let job = client.state.unsubscribeJobs.first(where: { $0.matches(message) }) {
                UnsubscribeRequestRow(job: job)
            } else if message.unsubscribeAvailable {
                VStack(alignment: .leading, spacing: 4) {
                    Button("Unsubscribe", systemImage: "envelope.badge.minus") {
                        desk.unsubscribeFeedbackMessageID = message.id
                        Task { await desk.run(.unsubscribe(message.id)) }
                    }
                    .controlSize(.small)
                    .help(unsubscribeHint)
                    .accessibilityHint(unsubscribeHint)
                    .accessibilityIdentifier("newsletter.unsubscribe")
                    Text("Filters the sender across accounts. Website steps use your Codex CLI sign-in.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if message.isAnnoyanceListed {
                HStack(spacing: 8) {
                    Label(message.isAnnoyanceHeld ? "Held by your Annoyance List" : "Allowed through as Important",
                          systemImage: message.isAnnoyanceHeld ? "bell.slash" : "star")
                    Spacer(minLength: 4)
                    Button("Manage Senders…") { desk.sheet = .annoyanceList(sender: nil) }
                        .buttonStyle(.link)
                }.font(.callout).foregroundStyle(.secondary)
            }
            if showsSummary {
                Button {
                    Task {
                        summarizing = true
                        await desk.run(.summarize(message.id))
                        summarizing = false
                    }
                } label: { Label(summarizing ? "Summarizing…" : "Summarize", systemImage: "text.quote") }
                    .disabled(summarizing).controlSize(.small)
            }
            if showsSummary, !client.state.summary.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Conversation summary").font(.headline)
                    Text(client.state.summary).textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
            }
            Divider()
            // A revised assessment immediately reapplies the default display format.
            MessageBody(message: message).id(message.riskBand)
            if !message.attachments.isEmpty {
                Divider()
                Text("Attachments").font(.headline)
                ForEach(message.attachments) { item in
                    Button {
                        preview = item.localURL
                    } label: {
                        HStack {
                            Image(systemName: "paperclip")
                            Text(item.name).lineLimit(1)
                            Spacer()
                            Text(item.localURL == nil ? "Unavailable" : ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(9)
                    }.buttonStyle(.bordered).disabled(item.localURL == nil)
                }
            }
        }.padding(24).frame(maxWidth: 820)
    }

    private var unsubscribeHint: String {
        let from = message.sender.contains("@") ? message.sender : message.senderAddress
        let scope = (try? UnsubscribeJob.companyRule(from: from))?.value ?? "this sender"
        return "Unsubscribe this account and add \(scope) to your Annoyance List across accounts."
    }

    private func createRule() {
        var rule = FilingRule()
        rule.accountID = message.accountID
        rule.sender = message.senderAddress
        rule.exactSubject = message.subject
        rule.category = FilingRule.suggestedCategory(message.category)
        if let match = client.state.accounts.first(where: { $0.id == message.accountID })?.folders.first(where: {
            $0.caseInsensitiveCompare(message.proposedFolder) == .orderedSame
        }) { rule.destination = match }
        desk.sheet = .rule(rule)
    }
}

struct MessageBody: View {
    let message: MessageItem
    @State private var formatChoice: Bool?
    @State private var formatError: String?
    @State private var htmlHeight: CGFloat = 32

    private var formatted: Binding<Bool> {
        Binding(get: { formatChoice ?? (message.riskBand == .safe) }, set: {
            formatError = nil
            formatChoice = $0
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let html = message.htmlBody, !html.isEmpty {
                Picker("Display format", selection: formatted) {
                    Text("Plain text").tag(false)
                    Text("Formatted").tag(true)
                }
                .pickerStyle(.segmented).fixedSize()
                if formatted.wrappedValue {
                    SafeMailHTML(html: html, heightChanged: { htmlHeight = $0 }, failure: { reason in
                        formatError = reason
                        formatChoice = false
                    })
                    .frame(maxWidth: .infinity)
                    .frame(height: htmlHeight)
                } else {
                    plainText
                }
            } else {
                plainText
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var plainText: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let formatError { Text(formatError).font(.caption).foregroundStyle(.secondary) }
            Text(message.body.isEmpty ? (message.snippet.isEmpty ? "No displayable text." : message.snippet) : message.body)
                .textSelection(.enabled).font(.body).lineSpacing(4)
        }
    }
}

extension TriageBand {
    var symbol: String {
        switch self {
        case .safe: "checkmark.shield.fill"
        case .suspicious: "exclamationmark.triangle.fill"
        case .scam: "exclamationmark.octagon.fill"
        }
    }

    var tint: Color {
        switch self {
        case .safe: .green
        case .suspicious: .orange
        case .scam: .red
        }
    }
}

extension MessageItem {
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

    func analysisVersionLabel(in state: ClientState) -> String {
        analysisVersionLabel(current: state.accounts.first { $0.id == accountID }?.settings.analysisRevision
            ?? state.analysisPromptVersion)
    }

    func analysisVersionLabel(current: String) -> String {
        guard let revision = analysisRevision, !revision.isEmpty else {
            if archiveExcluded { return "Outside automatic archive analysis" }
            return analysisSource.isEmpty ? "Awaiting analysis" : "Legacy · awaiting reanalysis"
        }
        let version = abbreviatedAnalysisRevision(revision)
        if current.isEmpty { return version }
        if revision == current { return "Current · " + version }
        return archiveExcluded ? "Previous · " + version : version + " · awaiting reanalysis"
    }
}

struct MailRiskIcon: View {
    let message: MessageItem

    var body: some View {
        Image(systemName: message.riskBand?.symbol ?? "questionmark.circle")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(message.riskBand?.tint ?? .secondary)
            .accessibilityLabel("Triage: \(message.riskLabel)")
            .help(message.riskBand == .safe ? "Looks safe · Completed triage found no warning signs." : message.riskLabel)
    }
}

struct MessageAssessment: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    @Environment(\.colorSchemeContrast) private var contrast
    let message: MessageItem
    @Binding var expanded: Bool
    var createRule: () -> Void

    var body: some View {
        let hasResult = !message.analysisSource.isEmpty || !message.explanation.isEmpty
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                MailRiskIcon(message: message).accessibilityHidden(true)
                Text(message.riskLabel).font(.subheadline.weight(.semibold))
                if message.needsAttention && !message.hasRiskWarning && !message.requiresReview && hasResult {
                    Label("Needs attention", systemImage: "clock").foregroundStyle(.secondary)
                }
                Spacer()
                if hasResult {
                    Button(expanded ? "Hide details" : "Show details") { expanded.toggle() }.buttonStyle(.link)
                }
            }
            if (message.hasRiskWarning || expanded), !message.explanation.isEmpty {
                Text(message.explanation).font(.callout).textSelection(.enabled)
                    .accessibilityIdentifier("triage.explanation")
            }
            if !message.smartTagSummary.isEmpty {
                LabeledContent("Smart Tags", value: message.smartTagSummary)
            }
            if expanded {
                LabeledContent("Importance", value: message.importance.isEmpty ? "Unassessed" : message.importance)
                if !message.analysisSource.isEmpty {
                    LabeledContent("Processed by", value: message.analysisSource == "codex" ? "Codex CLI" : message.analysisSource)
                }
                LabeledContent("Analysis prompt", value: message.analysisVersionLabel(in: client.state))
                    .help(message.analysisRevision ?? "This assessment has no recorded prompt version.")
                if !message.category.isEmpty { LabeledContent("Category", value: message.category) }
                if !message.proposedFolder.isEmpty { LabeledContent("Suggested folder", value: message.proposedFolder) }
                HStack {
                    Button("Create rule…", action: createRule)
                    Menu("Rate assessment") {
                        if !message.proposedFolder.isEmpty {
                            Button("Correct folder") { rate(correct: true, missedUrgent: false) }
                            Button("Incorrect folder") { rate(correct: false, missedUrgent: false) }
                        }
                        Button("Missed urgent mail") { rate(correct: false, missedUrgent: true) }
                    }
                }
                Button("Correct triage…") { desk.sheet = .correct(message) }
            }
        }
        .font(.caption).controlSize(.small)
        .padding(12)
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder((message.riskBand?.tint ?? .secondary).opacity(contrast == .increased ? 1 : 0.6),
                              lineWidth: contrast == .increased ? 2 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func rate(correct: Bool, missedUrgent: Bool) {
        Task { await desk.run(.reviewPrediction(message.id, correct: correct, missedUrgent: missedUrgent)) }
    }
}

struct CorrectionForm: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    let message: MessageItem
    @State private var attention: Bool
    @State private var review: Bool
    @State private var failure = ""

    init(message: MessageItem) {
        self.message = message
        _attention = State(initialValue: message.needsAttention)
        _review = State(initialValue: message.requiresReview)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Correct triage").font(.title2.bold())
            Text(message.subject).foregroundStyle(.secondary).lineLimit(2)
            Toggle("Show in Needs Attention", isOn: $attention)
            Toggle("Keep in Review", isOn: $review)
            if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Correction") {
                    Task {
                        do { try await client.perform(.correct(message.id, attention: attention, review: review)); dismiss() }
                        catch { failure = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 420)
    }
}
