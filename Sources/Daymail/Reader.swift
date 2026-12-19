import SwiftUI
import QuickLook
import DaymailBridge

struct Reader: View {
    @EnvironmentObject private var client: MailClient
    let message: MessageItem

    var body: some View {
        let messages = client.state.conversation
        let hasAnchor = messages.contains { $0.id == message.id }
        let members = hasAnchor ? messages : [message]
        let ready = hasAnchor && message.bodyLoadError == nil
        ConversationReader(anchor: message, messages: members) { id in
            try await client.conversationMessage(id, anchorID: message.id)
        }
        // Only a displayed, loaded anchor counts as an open. Repainting a card or
        // choosing Mark as Unread must not trigger another read.
        .task(id: ready) {
            guard ready else { return }
            await client.markDisplayedMessageRead(message.id)
        }
        .id([message.accountID, message.id])
    }
}

/// The one-based index displayed by the visible conversation inspector.
struct ConversationPositionKey: PreferenceKey {
    static var defaultValue: Int? { nil }
    static func reduce(value: inout Int?, nextValue: () -> Int?) {
        if let position = nextValue() { value = position }
    }
}

private struct ThreadSummaryHeader: View {
    let anchorID: String
    let progress: ThreadSummaryProgress?
    var position: (current: Int, total: Int)?
    var messageCounts: String?
    var expansion: Binding<Bool>?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let expansion {
                    Button { expansion.wrappedValue.toggle() } label: {
                        HStack(spacing: 5) {
                            title
                            Image(systemName: expansion.wrappedValue ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityValue(expansion.wrappedValue ? "Expanded" : "Collapsed")
                        .accessibilityIdentifier("conversation.disclosure")
                } else { title }
                Spacer(minLength: 0)
                if let position {
                    Text("\(position.current) / \(position.total)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize()
                        .accessibilityLabel("Current message")
                        .accessibilityValue("\(position.current) of \(position.total)")
                        .accessibilityIdentifier("conversation.position")
                        .preference(key: ConversationPositionKey.self, value: position.current)
                }
                if let progress { ThreadSummaryControl(anchorID: anchorID, progress: progress) }
            }
            .lineLimit(1)
            .frame(minHeight: 24)
            if let messageCounts {
                Text(verbatim: messageCounts).font(.subheadline).foregroundStyle(.secondary)
            }
            if let progress {
                Text(verbatim: progress.readerStatus)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("AI summaries")
                    .accessibilityValue(progress.readerStatus)
                    .accessibilityIdentifier("conversation.summaryProgress")
            }
        }
    }

    private var title: some View {
        Label(position == nil ? "Email summary" : "Conversation",
              systemImage: position == nil ? "text.alignleft" : "bubble.left.and.bubble.right")
            .font(.headline)
            .labelStyle(.titleAndIcon)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct ThreadSummaryControl: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    let anchorID: String
    let progress: ThreadSummaryProgress

    var body: some View {
        if progress.canMoveForward {
            Button {
                Task {
                    do {
                        try await client.perform(.prioritizeThreadSummaries(anchorID))
                    } catch is CancellationError {
                    } catch {
                        desk.failure = error.localizedDescription
                    }
                }
            } label: {
                symbol
            }
            .buttonStyle(.borderless)
            .help("Move this thread’s AI summaries to the front of the queue")
            .accessibilityLabel("Prioritize thread summaries")
            .accessibilityValue(progress.readerStatus)
            .accessibilityIdentifier("conversation.prioritizeSummaries")
        } else {
            symbol
                .help(progress.readerStatus)
                .accessibilityLabel("AI summaries")
                .accessibilityValue(progress.readerStatus)
        }
    }

    private var symbol: some View {
        Group {
            if progress.showsSpinner {
                ProgressView().progressViewStyle(.circular).controlSize(.small)
            } else if progress.phase == .complete {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            } else {
                Image(systemName: progress.canMoveForward ? "arrow.up.to.line" : "clock")
            }
        }
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
    }
}

extension ThreadSummaryProgress {
    var canMoveForward: Bool {
        if case .queued(let ahead) = phase, let ahead, ahead > 0 { return true }
        return hasUnprioritized
    }

    var showsSpinner: Bool {
        switch phase {
        case .generating: return true
        case .queued: return prioritized
        default: return false
        }
    }

    var readerStatus: String {
        let count = "\(completed) of \(total) ready"
        switch phase {
        case .queued(let ahead):
            guard let ahead else { return count + " · Queued" }
            return count + (ahead == 0 ? " · Up next" : " · \(ahead) ahead")
        case .generating: return count + " · Summarizing…"
        case .complete: return count
        case .waitingForModel: return count + " · Waiting for model"
        case .retry(let date): return count + " · Retry at " + date.formatted(date: .omitted, time: .shortened)
        case .paused: return count + " · Paused"
        }
    }
}

/// The store publishes chronological headers. The reader indexes that same snapshot newest first.
struct ReaderMessages: RandomAccessCollection {
    let chronological: [MessageItem]
    var startIndex: Int { 0 }
    var endIndex: Int { chronological.count }
    subscript(index: Int) -> MessageItem { chronological[endIndex - 1 - index] }
}

struct ConversationReader: View {
    @EnvironmentObject private var client: MailClient
    let anchor: MessageItem
    let messages: ReaderMessages
    let loadMessage: @MainActor (String) async throws -> MessageItem
    @State private var activeID: String?
    @State private var requestedID: String?
    @State private var showingDetails = false
    @State private var mapExpanded = true
    @State private var displays: [String: MessageDisplayState] = [:]

    init(anchor: MessageItem, messages chronologicalMessages: [MessageItem],
         loadMessage: @escaping @MainActor (String) async throws -> MessageItem) {
        self.anchor = anchor
        self.messages = ReaderMessages(chronological: chronologicalMessages)
        self.loadMessage = loadMessage
        _activeID = State(initialValue: anchor.id)
        _requestedID = State(initialValue: anchor.id)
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
                            if let summaryProgress {
                                if summaryProgress.prioritized || summaryProgress.showsSpinner {
                                    Text(verbatim: summaryProgress.readerStatus)
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                ThreadSummaryControl(anchorID: anchor.id, progress: summaryProgress)
                            }
                            Button {
                                showingDetails = true
                            } label: {
                                Label("Details", systemImage: "sidebar.right")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Show sender and conversation details")
                            .accessibilityIdentifier("conversation.compactMap")
                            .popover(isPresented: $showingDetails, arrowEdge: .bottom) {
                                inspector.frame(width: 284, height: 390)
                                    .background { numberShortcuts }
                            }
                        }.padding(.horizontal, 16).padding(.vertical, 9)
                        Divider()
                    }
                    if messages.count == 1 {
                        MessagePresentation(message: anchor, inConversation: false, earlierSnippet: nil, isCurrent: true,
                                            display: display(for: anchor.id))
                    } else {
                        timeline
                    }
                }
                if !compact {
                    Divider()
                    inspector.frame(width: min(300, max(236, available.size.width * 0.32)))
                }
            }
            .background {
                if !compact || !showingDetails { numberShortcuts }
            }
        }
        .background(.background)
    }

    // Keep numbered shortcuts available even for rows outside the history preview.
    @ViewBuilder private var numberShortcuts: some View {
        if messages.count > 1 {
            ZStack {
                ForEach(messages.prefix(9).enumerated(), id: \.element.id) { index, item in
                    Button("Jump to message \(index + 1)") { jump(to: item.id) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .option])
                }
            }
            .frame(width: 0, height: 0).clipped().opacity(0)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private var timeline: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(messages.enumerated(), id: \.element.id) { index, item in
                            ConversationCard(item: item, anchor: anchor, index: index,
                                             earlierSnippet: index + 1 < messages.count ? messages[index + 1].snippet : nil,
                                             isCurrent: (requestedID ?? activeID ?? anchor.id) == item.id,
                                             display: display(for: item.id),
                                             loadMessage: loadMessage)
                                .frame(minHeight: index == messages.count - 1 ? viewport.size.height : nil,
                                       alignment: .topLeading)
                                .background {
                                    if item.id == requestedID {
                                        GeometryReader { geometry in
                                            Color.clear.preference(key: RequestedCardOffset.self,
                                                value: geometry.frame(in: .named("conversation.document")).minY)
                                        }
                                    }
                                }
                                .id(item.id)
                        }
                    }.scrollTargetLayout()
                        .coordinateSpace(name: "conversation.document")
                }
                .scrollPosition(id: $activeID, anchor: .top)
                .onChange(of: requestedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
                // Realign a jump when a body above it changes height. Wheel movement
                // changes the viewport offset, but leaves the card's document offset alone.
                .onPreferenceChange(RequestedCardOffset.self) { offset in
                    if let id = requestedID, offset != nil { proxy.scrollTo(id, anchor: .top) }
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

    private var summaryProgress: ThreadSummaryProgress? {
        guard let progress = client.state.threadSummaryProgress, progress.total > 0,
              progress.conversationID == anchor.conversationID else { return nil }
        return progress
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if messages.count > 1 {
                    ConversationMap(messages: messages, anchorID: anchor.id, progress: summaryProgress, currentIndex: currentIndex,
                                    modelInstalled: client.state.modelInstalled, expanded: $mapExpanded, jump: jump)
                    Divider()
                } else if !anchor.isServerDraft {
                    VStack(alignment: .leading, spacing: 8) {
                        ThreadSummaryHeader(anchorID: anchor.id, progress: summaryProgress)
                        SidebarMessageRecap(sender: anchor.readerSender, text: anchor.readerRecap(modelInstalled: client.state.modelInstalled))
                        if !client.state.modelInstalled && anchor.awaitsReaderRecap {
                            modelSetupHint
                        }
                    }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
                let owner = client.state.accounts.first { $0.id == anchor.accountID }?.settings.address ?? ""
                SenderProfilePanel(accountID: anchor.accountID, addresses: anchor.profileAddresses(excluding: owner),
                                   message: anchor)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func jump(to id: String) {
        showingDetails = false
        requestedID = id
        activeID = id
    }

    // Keep a card's choice while its body is temporarily unloaded or its verdict is refreshed.
    private func display(for id: String) -> Binding<MessageDisplayState> {
        Binding(get: { displays[id] ?? MessageDisplayState() }, set: { displays[id] = $0 })
    }
}

@MainActor private var modelSetupHint: some View {
    Text("To generate summaries, install the local model in Settings → Intelligence.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
}

private struct SidebarMessageRecap: View {
    let sender: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: sender)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            Text(verbatim: text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct RequestedCardOffset: PreferenceKey {
    static var defaultValue: CGFloat? { nil }
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let offset = nextValue() { value = offset }
    }
}

private struct ConversationMap: View {
    let messages: ReaderMessages
    let anchorID: String
    let progress: ThreadSummaryProgress?
    let currentIndex: Int
    let modelInstalled: Bool
    @Binding var expanded: Bool
    var jump: (String) -> Void
    @FocusState private var focusedID: String?

    @State private var preview = SidebarHistoryPreview.conversation
    @State private var keyboardPageID: String?

    private var visibleIndices: Range<Int> {
        let centerID = keyboardPageID ?? anchorID
        let center = messages.firstIndex { $0.id == centerID } ?? 0
        return preview.indices(around: center, total: messages.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let sent = messages.count(where: \.isConversationSent)
            VStack(alignment: .leading, spacing: 4) {
                ThreadSummaryHeader(anchorID: anchorID, progress: progress, position: (currentIndex + 1, messages.count),
                                    messageCounts: "\(messages.count) messages · \(sent) sent · \(messages.count - sent) received",
                                    expansion: $expanded)
                if expanded && !modelInstalled && visibleIndices.contains(where: { messages[$0].awaitsReaderRecap }) {
                    modelSetupHint
                }
            }
            if expanded { messageRows }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .onKeyPress(.upArrow) { expanded ? step(-1) : .ignored }
        .onKeyPress(.downArrow) { expanded ? step(1) : .ignored }
    }

    @ViewBuilder private var messageRows: some View {
        VStack(spacing: 0) {
            ForEach(visibleIndices, id: \.self) { index in
                if index != visibleIndices.lowerBound {
                    Divider().padding(.leading, 38)
                }
                row(at: index)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        if preview.limit < messages.count {
            Button("Expand to see more") { preview.expand() }
                .buttonStyle(.link)
                .accessibilityHint("Show more messages from this conversation")
                .accessibilityIdentifier("conversation.expandMap")
        }
        if preview.isExpanded {
            Button("Show less") {
                preview.collapse()
                keyboardPageID = nil
            }
                .buttonStyle(.link)
                .accessibilityIdentifier("conversation.collapseMap")
        }
    }

    private func row(at index: Int) -> some View {
        let item = messages[index]
        let current = index == currentIndex
        let recap = item.readerRecap(modelInstalled: modelInstalled)
        return Button {
            jump(item.id)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Text("\(index + 1)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 4).frame(minWidth: 22, minHeight: 22)
                    .foregroundStyle(current ? Color.accentColor : .secondary)
                    .background(current ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.10), in: Capsule())
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.readerSender).font(.body.weight(.semibold))
                        .lineLimit(2)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) { metadata(for: item) }.fixedSize()
                        VStack(alignment: .leading, spacing: 2) { metadata(for: item) }
                    }
                    Text(verbatim: recap)
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8).padding(.vertical, 9)
            .background(current ? Color.accentColor.opacity(0.10) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedID, equals: item.id)
        .accessibilityLabel("Message \(index + 1) of \(messages.count), \(item.directionTitle), \(item.readerSender), \(item.date.formatted())")
        .accessibilityValue(Text(verbatim: recap))
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityIdentifier("conversation.jump." + item.id)
        .contextMenu { CopyAIContextButton(message: item) }
    }

    @ViewBuilder private func metadata(for item: MessageItem) -> some View {
        Label {
            Text(item.directionTitle)
        } icon: {
            Image(systemName: item.directionSymbol).foregroundStyle(item.directionTint)
        }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
        Text(item.date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
            .font(.caption).foregroundStyle(.secondary)
    }

    private func step(_ delta: Int) -> KeyPress.Result {
        let focusedIndex = messages.firstIndex { $0.id == focusedID } ?? currentIndex
        let next = focusedIndex + delta
        guard messages.indices.contains(next) else { return .ignored }
        // Only a deliberate move of keyboard focus may page the index while navigating.
        if !visibleIndices.contains(next) { keyboardPageID = messages[next].id }
        focusedID = messages[next].id
        jump(messages[next].id)
        return .handled
    }
}

private struct ConversationCard: View {
    let item: MessageItem
    let anchor: MessageItem
    let index: Int
    let earlierSnippet: String?
    let isCurrent: Bool
    @Binding var display: MessageDisplayState
    let loadMessage: @MainActor (String) async throws -> MessageItem
    @State private var hydrated: MessageItem?
    @State private var hydratedFor: MessageItem?
    @State private var contentHeight: CGFloat = 0
    @State private var failure: String?
    @State private var retry = 0
    @State private var lastAnchorAttempt = 0
    @State private var retryingAnchor = false

    // A prepared recap can arrive while a reader is scrolling. Only body or header changes need a reload.
    private var bodyLoadHeader: MessageItem {
        var header = item
        header.savedMessageSummary = nil
        header.savedConversationSummary = nil
        header.conversationSummaryUpdating = nil
        header.loadedSummaryRevision = nil
        return header
    }

    private var displayed: MessageItem? {
        if item.id == anchor.id, anchor.bodyLoadError == nil { return anchor }
        return hydratedFor == bodyLoadHeader ? hydrated : nil
    }

    private var loadError: String? {
        failure ?? (item.id == anchor.id && !retryingAnchor ? anchor.bodyLoadError : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("\(index + 1)").font(.callout.monospacedDigit().weight(.semibold))
                    Label(item.directionTitle, systemImage: item.directionSymbol)
                        .font(.callout.weight(.semibold))
                    Spacer(minLength: 4)
                    Text(item.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .foregroundStyle(item.directionTint)
                Text(verbatim: item.readerSender).font(.headline)
            }
            .padding(.horizontal, 20).padding(.top, 14)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("conversation.byline." + item.id)
            .contextMenu { CopyAIContextButton(message: item) }
            if let message = displayed {
                MessagePresentation(message: message, inConversation: true, earlierSnippet: earlierSnippet,
                                    isCurrent: isCurrent, display: $display)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            } else {
                VStack(alignment: .leading, spacing: 9) {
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
        .task(id: LoadRequest(item: bodyLoadHeader, attempt: retry)) { await load() }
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
            hydratedFor = bodyLoadHeader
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

extension MessageItem {
    var readerSender: String {
        let from = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        if from.hasSuffix(">"), let bracket = from.firstIndex(of: "<"),
           !from[from.index(after: bracket)...].contains("<") {
            let name = from[..<bracket].trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !name.isEmpty { return name }
        } else if !from.isEmpty { return from }
        if !senderAddress.isEmpty { return senderAddress }
        return isConversationSent ? "You" : "Unknown sender"
    }

    var awaitsReaderRecap: Bool {
        !isServerDraft && (!archiveExcluded || isConversationSent) &&
            (savedMessageSummary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func readerRecap(modelInstalled: Bool) -> String {
        if let savedMessageSummary {
            let recap = MailRecap.compact(savedMessageSummary)
            if !recap.isEmpty { return recap }
        }
        return awaitsReaderRecap && modelInstalled ? "AI summary pending" : "No AI summary available."
    }
}

private extension MessageItem {
    var directionTitle: String { isConversationSent ? "Sent" : "Received" }
    var directionSymbol: String { isConversationSent ? "arrow.up.right" : "arrow.down.left" }
    var directionTint: Color { isConversationSent ? .blue : .purple }
}

struct CopyAIContextButton: View {
    @EnvironmentObject private var desk: Desk
    let message: MessageItem

    var body: some View {
        Button("Copy as AI Context", systemImage: "doc.on.doc") {
            Task { await desk.copyAIContext(for: message) }
        }
        .help("Copy this email and its conversation notes as Markdown, including names and addresses.")
    }
}

private struct MessagePresentation: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    let message: MessageItem
    let inConversation: Bool
    let earlierSnippet: String?
    let isCurrent: Bool
    @Binding var display: MessageDisplayState
    @State private var preview: URL?
    @State private var showingExplanation = false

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
                CopyAIContextButton(message: message)
                Divider()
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
                if !inConversation {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: message.readerSender).font(.headline)
                            .accessibilityIdentifier("message.byline." + message.id)
                        Spacer(minLength: 4)
                        Text(message.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }.textSelection(.enabled)
                }
                if !message.senderAddress.isEmpty && message.senderAddress != message.readerSender {
                    Text("From  " + message.senderAddress).font(.body).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !message.replyTo.isEmpty && message.replyTo.caseInsensitiveCompare(message.senderAddress) != .orderedSame {
                    Text("Reply to  " + message.replyTo).font(.body).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !message.recipients.isEmpty { Text("To  " + message.recipients).font(.body).foregroundStyle(.secondary).textSelection(.enabled) }
                if !message.cc.isEmpty { Text("Cc  " + message.cc).font(.body).foregroundStyle(.secondary).textSelection(.enabled) }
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
            Divider()
            MessageBody(message: message, display: $display, compose: { desk.compose($0) },
                        earlierSnippet: earlierSnippet)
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
        }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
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

extension MessageItem {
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
            if !message.proposedFolder.isEmpty {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Suggested folder").foregroundStyle(.secondary)
                        Label(message.proposedFolder, systemImage: "folder")
                    }
                    Spacer()
                    Button("Filing Rules…") { desk.showFilingSuggestions(account: message.accountID) }.buttonStyle(.link)
                }
            }
            if expanded {
                LabeledContent("Importance", value: message.importance.isEmpty ? "Unassessed" : message.importance)
                if !message.analysisSource.isEmpty {
                    LabeledContent("Processed by", value: message.analysisSource == "codex" ? "Codex CLI" : message.analysisSource)
                }
                LabeledContent("Analysis prompt", value: message.analysisVersionLabel(in: client.state))
                    .help(message.analysisRevision ?? "This assessment has no recorded prompt version.")
                if !message.category.isEmpty { LabeledContent("Category", value: message.category) }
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
        .font(.callout)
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
