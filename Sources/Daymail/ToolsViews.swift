import SwiftUI
import DaymailBridge
import MailStore

struct MailChatTurn: Identifiable {
    let id = UUID()
    let question: String
    var answer: ChatAnswer?
    var error: String?
}

struct MailChat: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var client: MailClient
    @State private var question = ""
    let open: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Search", selection: $desk.chatAccountID) {
                    Text("All accounts").tag(nil as String?)
                    ForEach(client.state.accounts) { account in
                        Text(account.settings.name.isEmpty ? account.settings.address : account.settings.name).tag(Optional(account.id))
                    }
                }.fixedSize().disabled(desk.chatRunning)
                Spacer()
                if !desk.turns.isEmpty { Button("Clear Conversation") { desk.turns = [] }.disabled(desk.chatRunning) }
            }.padding()
            Divider()
            if desk.turns.isEmpty {
                ContentUnavailableView("Ask about your mail", systemImage: "bubble.left.and.text.bubble.right",
                                       description: Text("Find a message or ask a question about a conversation. Answers link back to the messages used."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 22) {
                            ForEach(desk.turns) { turn in
                                VStack(alignment: .leading, spacing: 9) {
                                    Text(turn.question).font(.headline).textSelection(.enabled)
                                    if let answer = turn.answer {
                                        Text(answer.text).textSelection(.enabled).lineSpacing(3)
                                        ForEach(Array(answer.citations.enumerated()), id: \.offset) { index, id in
                                            Button {
                                                open(id)
                                            } label: {
                                                Label(client.state.messages.first(where: { $0.id == id })?.subject ?? "Source message \(index + 1)",
                                                      systemImage: "envelope")
                                            }.buttonStyle(.link)
                                        }
                                    } else if let error = turn.error {
                                        Text(error).foregroundStyle(.secondary).textSelection(.enabled)
                                    } else { ProgressView().controlSize(.small) }
                                }.frame(maxWidth: .infinity, alignment: .leading).id(turn.id)
                            }
                        }.padding(24).frame(maxWidth: 800)
                    }.onChange(of: desk.turns.count) { _, _ in
                        if let id = desk.turns.last?.id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                    }
                }
            }
            Divider()
            HStack(alignment: .bottom, spacing: 12) {
                TextField("Ask a question about your mail…", text: $question, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...4)
                Button("Ask", systemImage: "arrow.up") { ask() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                    .disabled(desk.chatRunning || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding()
        }
        .onChange(of: desk.chatAccountID) { _, _ in desk.turns = [] }
    }

    private func ask() {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !desk.chatRunning else { return }
        question = ""
        desk.chatRunning = true
        let priorSources = Array((desk.turns.last?.answer?.citations ?? []).prefix(8))
        let turn = MailChatTurn(question: text)
        desk.turns.append(turn)
        Task {
            defer { desk.chatRunning = false }
            do {
                try await client.perform(.ask(text, accountID: desk.chatAccountID, continuing: priorSources))
                if let index = desk.turns.firstIndex(where: { $0.id == turn.id }) {
                    if let answer = client.state.answer { desk.turns[index].answer = answer }
                    else { desk.turns[index].error = "No answer available. Check the local model in Settings." }
                }
            } catch {
                if let index = desk.turns.firstIndex(where: { $0.id == turn.id }) { desk.turns[index].error = error.localizedDescription }
            }
        }
    }
}

struct AnnoyanceSenderButton: View {
    @EnvironmentObject private var desk: Desk
    let message: MessageItem

    var body: some View {
        let fromHasAddress = message.sender.contains("@") || message.sender.contains("<") || message.sender.contains(">")
        let sender = MailAnnoyanceRule.senderAddress(fromHasAddress ? message.sender : message.senderAddress)
        Button(message.isAnnoyanceListed ? "Manage Annoyance List…" : "Add to Annoyance List…",
               systemImage: "bell.slash") {
            desk.sheet = .annoyanceList(sender: sender)
        }
        .disabled(sender == nil)
    }
}

extension UnsubscribeJob {
    var hasBrowserHandoff: Bool {
        handoffURL != nil && (phase == .needsUser || phase == .failed)
    }

    var statusTitle: String {
        switch phase {
        case .queued: "Unsubscribe queued"
        case .working: "Unsubscribing…"
        case .requested: "Unsubscribe requested"
        case .confirmed: confirmedAllMarketing ? "Unsubscribed from all marketing" : "Unsubscribed"
        case .needsUser: "Unsubscribe needs attention"
        case .failed: "Unsubscribe failed"
        }
    }
}

struct UnsubscribeRequestRow: View {
    @EnvironmentObject private var client: MailClient
    let job: UnsubscribeJob
    @State private var running = false
    @State private var errorText: String?
    @State private var showingBrowserSetup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(job.statusTitle).font(.callout.weight(.medium))
                Spacer(minLength: 4)
                if job.hasBrowserHandoff {
                    Button("Finish in browser") { perform(.finishUnsubscribe(job.id)) }
                        .accessibilityIdentifier("unsubscribe.finish")
                }
                if job.phase == .failed {
                    Button("Retry") { perform(.unsubscribe(job.messageID)) }
                        .accessibilityIdentifier("unsubscribe.retry")
                }
            }
            .buttonStyle(.link)
            let account = client.state.accounts.first { $0.id == job.accountID }?.settings
            let name = (account?.name.isEmpty == false ? account?.name : account?.address) ?? job.recipient
            Text(verbatim: [job.ruleValue, name].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if !job.detail.isEmpty { Text(verbatim: job.detail).font(.caption).textSelection(.enabled) }
            if let errorText { Text(errorText).font(.caption).foregroundStyle(.red) }
            if job.hasBrowserHandoff {
                Button("Check browser setup…") { showingBrowserSetup = true }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("unsubscribe.checkSetup")
                    .popover(isPresented: $showingBrowserSetup) {
                        UnsubscribeSetupCheck()
                            .padding(18)
                            .frame(width: 390, alignment: .leading)
                    }
            }
        }
        .disabled(running)
        .accessibilityElement(children: .contain)
    }

    private func perform(_ action: ClientAction) {
        running = true
        errorText = nil
        Task {
            defer { running = false }
            do { try await client.perform(action) }
            catch { errorText = error.localizedDescription }
        }
    }
}

struct AnnoyanceListEditor: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    @State private var kind: MailAnnoyanceRule.Kind = .sender
    @State private var address: String
    @State private var domain: String
    @State private var errorText: String?
    @State private var saving = false
    private let openedFromMessage: Bool

    init(sender: String?) {
        _address = State(initialValue: sender ?? "")
        _domain = State(initialValue: sender?.split(separator: "@").last.map(String.init) ?? "")
        openedFromMessage = sender != nil
    }

    private var input: String { (kind == .sender ? address : domain).trimmingCharacters(in: .whitespacesAndNewlines) }
    private var alreadyListed: Bool {
        client.state.annoyanceRules.contains { $0.kind == kind && $0.value.caseInsensitiveCompare(input) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Annoyance List").font(.title2.bold())
            Text("Daymail holds incoming mail from these senders across all your accounts on this Mac. Messages assessed as safe and important go to your inbox with the Important tag.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Match", selection: $kind) {
                Text("Sender address").tag(MailAnnoyanceRule.Kind.sender)
                Text("Company domain").tag(MailAnnoyanceRule.Kind.domain)
            }
            .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("annoyance.scope")
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    TextField(kind == .sender ? "sender@example.com" : "example.com",
                              text: kind == .sender ? $address : $domain)
                        .accessibilityLabel(kind == .sender ? "Sender address" : "Company domain")
                        .accessibilityIdentifier("annoyance.value")
                        .onSubmit { if canAdd { add() } }
                    Button("Add") { add() }
                        .disabled(!canAdd).accessibilityIdentifier("annoyance.add")
                }
                Text(alreadyListed ? "Already on your list." : (kind == .sender
                     ? "Only mail from this address." : "All addresses at this domain and its subdomains."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let errorText {
                Text(errorText).font(.callout).foregroundStyle(.red)
            }
            if !client.state.annoyanceRules.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(client.state.annoyanceRules, id: \.id) { rule in
                            HStack(spacing: 10) {
                                Image(systemName: rule.kind == .sender ? "at" : "globe").foregroundStyle(.secondary)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: rule.value).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                    Text(rule.kind == .sender ? "Sender address" : "Domain and subdomains")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button { perform(.removeAnnoyanceRule(rule.id)) } label: {
                                    Label("Remove " + rule.value, systemImage: "minus.circle")
                                }
                                .buttonStyle(.borderless).labelStyle(.iconOnly)
                                .help("Remove " + rule.value).accessibilityIdentifier("annoyance.remove." + rule.id)
                            }
                        }
                    }.padding(.trailing, 4)
                }
                .frame(height: min(CGFloat(client.state.annoyanceRules.count) * 38, 190))
            }
            if !client.state.unsubscribeJobs.isEmpty {
                Divider()
                Text("Unsubscribe requests").font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(client.state.unsubscribeJobs) { job in
                            UnsubscribeRequestRow(job: job)
                        }
                    }.padding(.trailing, 4)
                }.frame(height: min(CGFloat(client.state.unsubscribeJobs.count) * 86, 175))
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .disabled(saving)
        .padding(24).frame(width: 470)
        .onChange(of: kind) { errorText = nil }
        .onChange(of: input) { errorText = nil }
    }

    private var canAdd: Bool { !input.isEmpty && !alreadyListed && !saving }

    private func add() {
        perform(.addAnnoyanceRule(kind, input)) {
            if openedFromMessage { dismiss() }
            else if kind == .sender { address = "" }
            else { domain = "" }
        }
    }

    private func perform(_ action: ClientAction, success: @escaping () -> Void = {}) {
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do { try await client.perform(action); success() }
            catch { errorText = error.localizedDescription }
        }
    }
}

struct RulesView: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    @State private var removal: FilingRule?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(client.state.evaluationStatus.isEmpty ? "Choose a destination for recurring mail or review AI folder suggestions." : client.state.evaluationStatus)
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Add Rule…", systemImage: "plus") {
                    var rule = FilingRule()
                    rule.accountID = client.state.accounts.first?.id ?? ""
                    desk.sheet = .rule(rule)
                }.disabled(client.state.accounts.isEmpty)
            }.padding()
            Divider()
            if client.state.rules.isEmpty {
                ContentUnavailableView("No filing rules", systemImage: "arrow.triangle.branch",
                                       description: Text("Add a rule here or create one from a message."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(client.state.rules) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(rule.sender).font(.headline)
                            if let subject = rule.exactSubject {
                                Text("Subject matches “\(subject)”").font(.callout).lineLimit(2)
                            } else {
                                Text(rule.category.isEmpty ? "Any AI category" : "AI category · " + rule.category)
                                    .font(.callout)
                            }
                            Label(rule.destination, systemImage: "folder").font(.callout)
                            if let account = desk.account(rule.accountID) { Text(account.address).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Text(rule.enabled ? "Approved" : "Unapproved").font(.caption).foregroundStyle(.secondary)
                        Button("Edit…") { desk.sheet = .rule(rule) }
                        Button(role: .destructive) { removal = rule } label: { Label("Delete rule", systemImage: "trash") }.labelStyle(.iconOnly)
                    }.padding(.vertical, 4)
                }
            }
        }
        .confirmationDialog("Delete this filing rule?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            presenting: removal) { rule in
            Button("Delete Rule", role: .destructive) { Task { await desk.run(.removeRule(rule.id)) } }
        }
    }
}

extension FilingRule {
    static let categories = ["Action", "Finance", "Receipts", "Newsletters", "Personal", "Work", "Other"]
    static func suggestedCategory(_ text: String) -> String {
        categories.first { $0.caseInsensitiveCompare(text) == .orderedSame } ?? ""
    }
}

struct RuleEditor: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    @State private var rule: FilingRule
    @State private var matchesSubject: Bool
    @State private var subject: String
    @State private var errorText = ""
    @State private var saving = false
    init(rule: FilingRule) {
        _rule = State(initialValue: rule)
        _matchesSubject = State(initialValue: rule.exactSubject != nil)
        _subject = State(initialValue: rule.exactSubject ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Filing rule").font(.title2.bold())
            Form {
                Picker("Account", selection: $rule.accountID) {
                    ForEach(client.state.accounts) { account in Text(account.settings.address).tag(account.id) }
                }
                TextField("Sender address", text: $rule.sender)
                Picker("Match sender and", selection: $matchesSubject) {
                    Text("AI category").tag(false)
                    Text("Exact subject").tag(true)
                }
                if matchesSubject {
                    TextField("Exact subject", text: $subject)
                    Text("The entire subject must match, including capitalization.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("Category", selection: $rule.category) {
                        Text("Any category").tag("")
                        ForEach(FilingRule.categories, id: \.self) { Text($0).tag($0) }
                    }
                }
                Picker("Destination", selection: $rule.destination) {
                    Text("Choose a folder").tag("")
                    ForEach(client.state.accounts.first { $0.id == rule.accountID }?.folders ?? [], id: \.self) { path in Text(path).tag(path) }
                }
                Toggle("Approve this rule", isOn: $rule.enabled)
                if matchesSubject {
                    Text("With automatic filing enabled for this account, new matches move to your chosen folder. Local AI keeps important, suspicious or uncertain mail in the inbox.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Daymail suggests this folder when the sender and category match.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !errorText.isEmpty { Text(errorText).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Rule") {
                    saving = true
                    var savedRule = rule
                    savedRule.sender = rule.sender.trimmingCharacters(in: .whitespacesAndNewlines)
                    savedRule.exactSubject = matchesSubject ? subject : nil
                    if matchesSubject { savedRule.category = "" }
                    Task {
                        do { try await client.perform(.saveRule(savedRule)); dismiss() }
                        catch { errorText = error.localizedDescription; saving = false }
                    }
                }.disabled(saving || rule.sender.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                           || (matchesSubject && subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                           || rule.destination.isEmpty || rule.accountID.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 490)
        .onChange(of: rule.accountID) { _, _ in rule.destination = "" }
        .onChange(of: matchesSubject) { _, _ in rule.enabled = false }
    }
}

struct NewFolderForm: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    let accountID: String
    @State private var name = ""
    @State private var errorText = ""
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New folder").font(.title2.bold())
            TextField("Folder name", text: $name)
            if !errorText.isEmpty { Text(errorText).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create Folder") {
                    saving = true
                    Task {
                        do { try await client.perform(.createFolder(accountID: accountID, path: name.trimmingCharacters(in: .whitespacesAndNewlines))); dismiss() }
                        catch { errorText = error.localizedDescription; saving = false }
                    }
                }.keyboardShortcut(.defaultAction).disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 370)
    }
}

struct ActivityView: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    @State private var undoing: String?

    var body: some View {
        if client.state.activity.isEmpty {
            ContentUnavailableView("No activity yet", systemImage: "clock.arrow.circlepath",
                                   description: Text("Mail decisions and folder changes appear here."))
        } else {
            List(client.state.activity) { entry in
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: entry.canUndo ? "folder" : "clock").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title).font(.headline)
                        if !entry.detail.isEmpty { Text(entry.detail).font(.callout).textSelection(.enabled) }
                        Text(entry.date.formatted()).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if entry.canUndo {
                        Button("Undo") {
                            undoing = entry.id
                            Task { await desk.run(.undo(entry.id)); undoing = nil }
                        }.disabled(undoing != nil)
                    }
                }.padding(.vertical, 6)
            }
        }
    }
}
