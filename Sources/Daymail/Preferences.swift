import SwiftUI
import ServiceManagement
import DaymailBridge

struct Preferences: View {
    var updates: SoftwareUpdates? = nil
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    @State private var editing: AccountSettings?
    @State private var choosingAppleMail = false
    @State private var budget = 10.0
    @State private var apiKey = ""
    @State private var cloudModel = ""
    @State private var message = ""
    @State private var removeModel = false
    @State private var confirmClear = false
    @State private var removeKey = false
    @State private var checkingCodex = false
    @State private var launchAtLogin = false
    @State private var showingDiagnostics = false

    var body: some View {
        TabView {
            Form {
                Section("Mail accounts") {
                    ForEach(client.state.accounts) { account in
                        LabeledContent {
                            Button("Edit…") { editing = account.settings }
                        } label: {
                            Text(account.settings.name.isEmpty ? account.settings.address : account.settings.name)
                            if !account.settings.name.isEmpty { Text(account.settings.address) }
                        }
                    }
                    Button("Use Apple Mail Accounts…", systemImage: "envelope") { choosingAppleMail = true }
                    Button("Add IMAP Account…", systemImage: "plus") { editing = AccountSettings() }
                }
                Section("Background mail") {
                    MailNotificationControls()
                    Toggle("Launch Daymail at login", isOn: Binding(get: { launchAtLogin }, set: updateLaunch))
                }
                if let updates { UpdateSettings(updates: updates) }
                Section("Diagnostics") {
                    Button("Open Diagnostic Log…", systemImage: "list.bullet.rectangle") { showingDiagnostics = true }
                }
                feedback
            }.formStyle(.grouped).tabItem { Label("General", systemImage: "gearshape") }
            Form {
                ArchiveAnalysisSettings()
                Section("On-device model") {
                    LabeledContent("Status", value: client.state.modelStatus)
                    if client.state.modelInstalled {
                        Button("Remove Download…", role: .destructive) { removeModel = true }
                    } else {
                        Button(client.state.isInstallingModel ? "Installing…" : "Download Local Model") {
                            Task { await run(.installModel) }
                        }.disabled(client.state.isInstallingModel)
                    }
                }
                Section("OpenAI API") {
                    LabeledContent("API key", value: client.state.hasAPIKey ? "Saved in Keychain" : "No key configured")
                    SecureField(client.state.hasAPIKey ? "Replace API key" : "OpenAI API key", text: $apiKey)
                    Picker("API model", selection: $cloudModel) {
                        Text("GPT-6.2 Sol").tag("gpt-6.2-sol")
                        Text("GPT-6.2 Astra").tag("gpt-6.2-astra")
                    }
                    TextField("Monthly API budget (USD)", value: $budget, format: .number)
                    LabeledContent("Estimated API spending this month", value: client.state.spending.formatted(.currency(code: "USD")))
                    Text("Accounts using the OpenAI API send locally redacted text and public domains when local analysis is uncertain. Remaining context can identify a person. OpenAI may keep abuse-monitoring logs.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Save API Settings") {
                            Task {
                                await run(.setCloud(key: apiKey.isEmpty ? nil : apiKey, model: cloudModel, budget: budget))
                                apiKey = ""
                            }
                        }.disabled(cloudModel.isEmpty || !budget.isFinite || budget < 0)
                        if client.state.hasAPIKey { Button("Remove Key…", role: .destructive) { removeKey = true } }
                    }
                }.onAppear { client.refreshAPIKeyStatus() }
                Section("Codex CLI") {
                    LabeledContent("Connection", value: client.state.codexStatus)
                    Button(checkingCodex ? "Checking…" : "Check Again") {
                        Task { await checkCodex() }
                    }.disabled(checkingCodex)
                    Text("Codex sends locally filtered material to OpenAI under your ChatGPT sign-in. It writes replies unless a saved profile keeps them local. Other eligible tasks use Codex when local analysis is uncertain. Profile analysis sends only the counts you approve. Plan limits apply.")
                        .font(.caption).foregroundStyle(.secondary)
                }.task { await checkCodex() }
                feedback
            }.formStyle(.grouped).tabItem { Label("Intelligence", systemImage: "cpu") }
            VStack(alignment: .leading, spacing: 12) {
                Text("Cloud requests").font(.title2.bold())
                if client.state.cloudPayloads.isEmpty {
                    ContentUnavailableView("No recorded requests", systemImage: "lock.shield")
                } else {
                    List(client.state.cloudPayloads) { entry in
                        DisclosureGroup {
                            Text(entry.detail).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        } label: { VStack(alignment: .leading) { Text(entry.title); Text(entry.date.formatted()).font(.caption).foregroundStyle(.secondary) } }
                    }
                    Button("Delete Local Payload History…", role: .destructive) { confirmClear = true }
                }
                feedback
            }.padding().tabItem { Label("Privacy", systemImage: "hand.raised") }
            DotAccessSettings().tabItem { Label("Assistant Access", systemImage: "person.badge.key") }
        }
        .frame(width: 580, height: 565)
        .sheet(isPresented: $showingDiagnostics) { DiagnosticLogView() }
        .sheet(item: $editing) { settings in AccountEditor(settings: settings) }
        .sheet(isPresented: $choosingAppleMail) { AppleMailAccountPicker() }
        .onAppear {
            budget = client.state.budget
            cloudModel = client.state.cloudModel
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
        .confirmationDialog("Remove downloaded model?", isPresented: $removeModel) {
            Button("Remove Model", role: .destructive) { Task { await run(.removeModel) } }
        }
        .confirmationDialog("Remove the OpenAI API key?", isPresented: $removeKey) {
            Button("Remove Key", role: .destructive) { Task { await run(.setCloud(key: "", model: cloudModel, budget: budget)) } }
        }
        .confirmationDialog("Delete local cloud request history?", isPresented: $confirmClear) {
            Button("Delete History", role: .destructive) { Task { await run(.clearPayloads) } }
        }
    }

    @ViewBuilder private var feedback: some View {
        if !message.isEmpty { Text(message).font(.caption).textSelection(.enabled) }
    }

    private func updateLaunch(_ enabled: Bool) {
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                launchAtLogin = SMAppService.mainApp.status == .enabled
                if SMAppService.mainApp.status == .requiresApproval { message = "Enable Daymail in System Settings → General → Login Items." }
            } catch { message = error.localizedDescription }
        }
    }

    private func run(_ action: ClientAction) async {
        do { try await client.perform(action); message = "Settings updated." }
        catch { message = error.localizedDescription }
    }

    @MainActor private func checkCodex() async {
        guard !checkingCodex else { return }
        checkingCodex = true
        await client.refreshCodexStatus()
        checkingCodex = false
    }
}

struct ArchiveAnalysisSettings: View {
    @EnvironmentObject private var client: MailClient

    var body: some View {
        Section("Mail analysis") {
            let revision = client.state.analysisPromptVersion
            LabeledContent("Current prompt", value: revision.isEmpty ? "Loading…" : abbreviatedAnalysisRevision(revision))
                .help(revision)
            LabeledContent("Archive analysis", value: client.state.archiveAnalysisStatus)
        }
    }
}

struct AppleMailAccountPicker: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var discoveryError: String?
    @State private var connectionError: String?
    @State private var connecting: String?
    @State private var addresses: [String: String] = [:]
    private let onClose: (() -> Void)?

    init(onClose: (() -> Void)? = nil) { self.onClose = onClose }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Apple Mail accounts").font(.title2.bold())
            Text("Choose accounts to use in Daymail. Apple Mail handles sign-in. Analysis starts in Local Only mode.")
                .foregroundStyle(.secondary)
            if loading {
                ProgressView("Finding accounts in Apple Mail…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let discoveryError {
                ContentUnavailableView("Couldn’t load accounts", systemImage: "envelope.badge",
                                       description: Text(discoveryError))
            } else if client.state.appleMailAccounts.isEmpty {
                ContentUnavailableView("No accounts found", systemImage: "tray",
                                       description: Text("Enable Mail for an account in System Settings → Internet Accounts, then refresh."))
            } else {
                List(client.state.appleMailAccounts) { account in
                    let linked = client.state.accounts.first { $0.settings.appleMailAccountID == account.id }
                    let address = addresses[account.id].flatMap { account.addresses.contains($0) ? $0 : nil }
                        ?? account.addresses.first ?? ""
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(account.name.isEmpty ? address : account.name).fontWeight(.medium)
                            if let linked {
                                Text(linked.settings.address).foregroundStyle(.secondary)
                            } else if account.addresses.count > 1 {
                                Picker("Sending address", selection: Binding(
                                    get: { address }, set: { addresses[account.id] = $0 }
                                )) {
                                    ForEach(account.addresses, id: \.self) { Text($0).tag($0) }
                                }.fixedSize()
                            } else {
                                Text(address.isEmpty ? "No sending address" : address).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if linked != nil {
                            Label("Connected", systemImage: "checkmark").foregroundStyle(.secondary)
                        } else {
                            Button(connecting == account.id ? "Connecting…" : "Connect") {
                                Task { await connect(account.id, address: address) }
                            }.disabled(address.isEmpty || connecting != nil)
                        }
                    }.padding(.vertical, 4)
                }.listStyle(.inset)
            }
            if let connectionError {
                Text(connectionError).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await discover() } }
                    .disabled(loading || connecting != nil)
                Spacer()
                Button("Done") { if let onClose { onClose() } else { dismiss() } }
                    .keyboardShortcut(.cancelAction).disabled(connecting != nil)
            }
        }
        .padding(20).frame(width: 520, height: 380)
        .task { await discover() }
    }

    private func discover() async {
        loading = true
        discoveryError = nil
        connectionError = nil
        defer { loading = false }
        do { try await client.perform(.discoverAppleMailAccounts) }
        catch is CancellationError {}
        catch { discoveryError = error.localizedDescription }
    }

    private func connect(_ id: String, address: String) async {
        guard connecting == nil else { return }
        connecting = id
        connectionError = nil
        defer { connecting = nil }
        do { try await client.perform(.connectAppleMailAccount(id: id, address: address)) }
        catch { connectionError = error.localizedDescription }
    }
}

struct AccountEditor: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    @State private var settings: AccountSettings
    @State private var password = ""
    @State private var errorText = ""
    @State private var saving = false
    @State private var remove = false
    @State private var profileKind: AccountProfileKind?
    private let onClose: (() -> Void)?

    init(settings: AccountSettings, onClose: (() -> Void)? = nil) {
        _settings = State(initialValue: settings)
        self.onClose = onClose
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    var body: some View {
        let existing = client.state.accounts.contains { $0.id == settings.id }
        let linked = settings.appleMailAccountID != nil
        VStack(spacing: 0) {
            Text(existing ? "Account settings" : "Add a mail account").font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            Form {
                Section("Identity") {
                    TextField("Account name", text: $settings.name, prompt: Text("Personal"))
                    if linked {
                        LabeledContent("Apple Mail address", value: settings.address)
                        Text("Apple Mail handles sign-in and sent copies. Daymail saves your drafts on this Mac.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        TextField("Email address", text: $settings.address)
                        TextField("Username", text: $settings.username, prompt: Text("Defaults to email address"))
                        SecureField(existing ? "Replace password (optional)" : "Password or app password", text: $password)
                    }
                }
                if !linked {
                    Section("Incoming mail") {
                        TextField("IMAP server", text: $settings.imapHost)
                        TextField("Port", value: $settings.imapPort, format: .number.grouping(.never))
                    }
                    Section("Outgoing mail") {
                        TextField("SMTP server", text: $settings.smtpHost)
                        TextField("Port", value: $settings.smtpPort, format: .number.grouping(.never))
                    }
                }
                Section("Advanced") {
                    if !linked, existing, let folders = client.state.accounts.first(where: { $0.id == settings.id })?.folders {
                        folderPicker("Sent mailbox", selection: $settings.sentFolder, folders: folders)
                        folderPicker("Drafts mailbox", selection: $settings.draftsFolder, folders: folders)
                    }
                    TextField("Trusted authentication service ID", text: Binding(
                        get: { settings.trustedAuthService ?? "" },
                        set: { settings.trustedAuthService = $0.isEmpty ? nil : $0 }
                    ))
                    Text("Optional. Enter the ID only if your receiving provider removes forged Authentication-Results headers before adding its own.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Filing and analysis") {
                    Picker("AI mode", selection: $settings.mode) {
                        Text("Local only").tag(AIMode.local)
                        Text("Local + OpenAI API").tag(AIMode.hybrid)
                        Text("Local + Codex CLI").tag(AIMode.codex)
                    }
                    if settings.mode == .codex {
                        Text("Codex writes replies using locally filtered context unless a saved profile keeps them on this Mac. Other eligible tasks use Codex when local analysis is uncertain. ChatGPT plan limits apply.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Allow automatic filing for this account", isOn: $settings.automation)
                    if !client.state.evaluationStatus.isEmpty { Text(client.state.evaluationStatus).font(.caption).foregroundStyle(.secondary) }
                    TextField("Signature", text: $settings.signature, axis: .vertical).lineLimit(1...4)
                }
                if let saved = client.state.accounts.first(where: { $0.id == settings.id })?.settings {
                    AccountAIContext(settings: $settings, ready: settings.address == saved.address &&
                        settings.mode == saved.mode && settings.sentFolder == saved.sentFolder &&
                        settings.username == saved.username && settings.imapHost == saved.imapHost &&
                        settings.signature == saved.signature && settings.draftsFolder == saved.draftsFolder) {
                            profileKind = $0
                        }
                } else {
                    AccountAIContext(settings: $settings)
                }
            }.formStyle(.grouped)
            if !errorText.isEmpty { Text(errorText).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(.horizontal) }
            HStack {
                if existing { Button("Remove Account…", role: .destructive) { remove = true } }
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save Account") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(saving || promptsTooLong || settings.address.isEmpty ||
                              (!linked && (settings.imapHost.isEmpty || settings.smtpHost.isEmpty
                               || (!existing && password.isEmpty) || !(1...65535).contains(settings.imapPort)
                               || !(1...65535).contains(settings.smtpPort))))
            }.padding()
        }.frame(width: 510, height: 620)
        .sheet(item: $profileKind) { kind in
            AccountProfileWizard(account: settings, kind: kind) { text in
                settings[profile: kind] = text
                profileKind = nil
            }.environmentObject(client)
        }
        .confirmationDialog("Remove this account from Daymail?", isPresented: $remove) {
            Button("Remove Account", role: .destructive) {
                Task {
                    do { try await client.perform(.removeAccount(settings.id)); close() }
                    catch { errorText = error.localizedDescription }
                }
            }
        } message: { Text("Local settings and cached mail for this account will be removed. Mail on the server is kept.") }
    }

    private var promptsTooLong: Bool {
        [settings.summaryBasePrompt, settings.replyBasePrompt, settings[profile: .mailbox],
         settings[profile: .writing]].compactMap { $0 }
            .contains { $0.count > AccountSettings.basePromptLimit }
    }

    private func folderPicker(_ title: String, selection: Binding<String?>, folders: [String]) -> some View {
        Picker(title, selection: selection) {
            Text("Automatic").tag(nil as String?)
            ForEach(folders, id: \.self) { Text($0).tag(Optional($0)) }
        }
    }

    private func save() {
        saving = true
        settings.address = settings.address.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.imapHost = settings.imapHost.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.smtpHost = settings.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if settings.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { settings.name = settings.address }
        if settings.appleMailAccountID == nil, settings.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            settings.username = settings.address
        }
        Task {
            do { try await client.perform(.saveAccount(settings, password: password)); close() }
            catch { errorText = error.localizedDescription; saving = false }
        }
    }
}

struct AccountAIContext: View {
    @Binding var settings: AccountSettings
    var ready = true
    var analyze: ((AccountProfileKind) -> Void)? = nil

    var body: some View {
        Section("AI context for this account") {
            Text("Describe your business or project, useful terminology, and how you want the AI to write. Leave a field empty to use the default prompt.")
                .font(.caption).foregroundStyle(.secondary)
            basePrompt("Summary base prompt", value: $settings.summaryBasePrompt,
                       example: "What is this project about? What should summaries focus on?")
            basePrompt("Reply base prompt", value: $settings.replyBasePrompt,
                       example: "What should replies know about your work? Include preferred tone and language.")
            Text("Summary and reply prompts also provide business context for spam and scam checks. Changes recheck older mail in the background without discarding your corrections. Saved on this Mac. Context is privacy-filtered before OpenAI API or Codex requests, which can remove names and details.")
                .font(.caption).foregroundStyle(.secondary)
            if analyze != nil {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Account profiles").font(.headline)
                    Text("Review patterns in cached mail when you choose. You can check the data before sharing it. Save Account applies edits and removals.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !ready {
                    Text("Save changes to the account, AI mode, folders or signature before analyzing.")
                        .font(.caption).foregroundStyle(.orange)
                }
                profile(.mailbox, title: "Mailbox context", button: "Analyze Mailbox",
                        detail: "Keeps classification, on-demand thread summaries and replies local. Changing it rechecks older mail.")
                profile(.writing, title: "Write Like Me guide", button: "Build Writing Style Guide",
                        detail: "Keeps reply suggestions and revisions local. No effect on priority, spam or scam checks.")
                Text("Using a profile requires the local model for these tasks, even if a provider wrote the profile.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func profile(_ kind: AccountProfileKind, title: String, button: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(button) { analyze?(kind) }.disabled(!ready)
                if settings[profile: kind] != nil {
                    Spacer()
                    Button("Remove", role: .destructive) { settings[profile: kind] = nil }
                        .accessibilityLabel("Remove " + title)
                }
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
            if settings[profile: kind] != nil {
                basePrompt(title, value: Binding(get: { settings[profile: kind] },
                    set: { settings[profile: kind] = $0 ?? "" }), example: "Clear to remove when you save.", full: true)
            }
        }.padding(.vertical, 4)
    }

    private func basePrompt(_ title: String, value: Binding<String?>, example: String, full: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            TextField(title, text: Binding(get: { value.wrappedValue ?? "" },
                                          set: { value.wrappedValue = $0.isEmpty ? nil : $0 }),
                      prompt: Text(example), axis: .vertical)
                .lineLimit(3...(full ? AccountSettings.basePromptLimit + 1 : 8)).textFieldStyle(.roundedBorder)
                .labelsHidden().multilineTextAlignment(.leading)
                .accessibilityLabel(title)
            Text("\((value.wrappedValue ?? "").count) / \(AccountSettings.basePromptLimit) characters")
                .font(.caption).foregroundStyle((value.wrappedValue ?? "").count > AccountSettings.basePromptLimit ? Color.red : Color.secondary)
        }.padding(.vertical, 4)
    }

}

struct AccountProfileWizard: View {
    private enum Step: Int { case scope = 1, privacy, running, review }
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    let account: AccountSettings
    let kind: AccountProfileKind
    let activate: (String) -> Void
    @State private var step = Step.scope
    @State private var years = 3
    @State private var local: Bool
    @State private var progress = ProfileCoverage()
    @State private var scan: AccountProfileScan?
    @State private var run: ProfileRun?
    @State private var proposal: AccountProfileProposal?
    @State private var text = ""
    @State private var error = ""

    init(account: AccountSettings, kind: AccountProfileKind, activate: @escaping (String) -> Void) {
        self.account = account
        self.kind = kind
        self.activate = activate
        _local = State(initialValue: account.mode == .local)
    }

    private var provider: String {
        account.mode == .codex ? "OpenAI via Codex CLI" : "OpenAI API · " + client.state.cloudModel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(kind == .writing ? "Build Writing Style Guide" : "Analyze Mailbox").font(.title2.bold())
                Spacer()
                Text("Step \(step.rawValue) of 4").foregroundStyle(.secondary)
            }
            Text(account.address).font(.headline).textSelection(.enabled)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch step {
                    case .scope: scope
                    case .privacy: privacy
                    case .running: running
                    case .review: review
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(2)
            }.id(step)
            if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                switch step {
                case .scope:
                    Button("Review Privacy") {
                        step = .privacy
                        preparePreview()
                    }.disabled(scan?.canAnalyze != true)
                case .privacy:
                    Button("Back") { error = ""; run = nil; scan = nil; step = .scope }
                    Button(local ? "Run on This Mac" : "Send Counts and Analyze Once") {
                        error = ""
                        step = .running
                    }.buttonStyle(.borderedProminent).disabled(run == nil || run?.local != local ||
                        (!local && account.mode == .hybrid && !client.state.hasAPIKey))
                case .running:
                    if !error.isEmpty {
                        Button("Review Privacy Again") { step = .privacy; preparePreview() }
                    }
                case .review:
                    Button("Use in Account Settings") { activate(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        .buttonStyle(.borderedProminent)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  text.count > AccountSettings.basePromptLimit)
                }
            }
        }.padding(22).frame(width: 625, height: 610)
        .onAppear { if account.mode == .hybrid { client.refreshAPIKeyStatus() } }
        .onChange(of: local) { if step == .privacy { preparePreview() } }
    }

    private var scope: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose the history to review").font(.headline)
            Picker("Look back", selection: $years) {
                ForEach([1, 3, 5, 10], id: \.self) { Text($0 == 1 ? "Last year" : "Last \($0) years").tag($0) }
            }.pickerStyle(.segmented)
            Text(kind == .writing
                 ? "Only cached Sent messages from this address or verified Apple Mail aliases. Daymail filters forwards, quoted history, signatures and repeated templates."
                 : "Cached incoming mail only. Daymail looks for common topics, requests and signals that may need attention.")
            Text("Up to 20,000 matching records in reverse indexing order. Only the first 2,400 characters of each text body are checked. No attachments or downloads.")
                .font(.callout).foregroundStyle(.secondary)
            if let scan {
                coverage(scan.coverage)
                if !scan.canAnalyze {
                    Text("No repeated patterns found. Try a longer period or check which messages are cached.")
                        .foregroundStyle(.orange)
                }
            } else if error.isEmpty {
                ProgressView("Checking cached mail on this Mac… \(progress.scanned) of \(progress.candidates)")
            }
            Divider()
            route
        }.task(id: years) {
            scan = nil
            error = ""
            progress = ProfileCoverage()
            do {
                let result = try await client.scanProfile(accountID: account.id, kind: kind, years: years) { value in
                    if !Task.isCancelled { progress = value }
                }
                try Task.checkCancellation()
                scan = result
            } catch {
                if !Task.isCancelled { self.error = "Daymail could not prepare safe counts. No data was sent. Try again." }
            }
        }
    }

    private func coverage(_ counts: ProfileCoverage) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(counts.eligible) eligible · \(counts.represented) represented in counts").font(.headline)
            Text("\(counts.scanned) of \(counts.candidates) candidates checked · \(counts.uncached) missing text · \(counts.duplicates) duplicates · \(counts.excluded) excluded · \(counts.clipped) shortened")
            if kind == .writing { Text("Primary address plus \(counts.aliases) verified aliases.") }
        }.font(.callout).padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
    }

    @ViewBuilder private var route: some View {
        if account.mode == .local {
            Text("Local only").font(.headline)
            Text("Save an external AI mode for this account to enable redacted analysis.").font(.callout)
        } else {
            Picker("Analysis", selection: $local) {
                Text(provider + " · Redacted counts (recommended)").tag(false)
                Text("Local only · On this Mac").tag(true)
            }.pickerStyle(.radioGroup)
            if !local && account.mode == .hybrid && !client.state.hasAPIKey {
                Text("Set an OpenAI API key in Settings before sending.").foregroundStyle(.orange)
            }
        }
        if step == .scope {
            Text("The configured provider is recommended for higher-quality synthesis. The local model may miss nuance or mix languages. Daymail never switches automatically.")
                .font(.callout).foregroundStyle(.secondary)
        }
        if step == .scope && !client.state.modelInstalled {
            Text("Install the local model in Settings for local analysis and to use active profiles.").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var privacy: some View {
        Text("Review what leaves this Mac").font(.headline)
        route
        if let run {
            if let scan {
                Text("\(run.recipient) · \(scan.coverage.represented) messages represented").bold()
            }
            Text(run.local ? "Nothing leaves this Mac. The local model sees the counts below." :
                "Only the counts below leave this Mac with fixed instructions and output format. No mail text, addresses, identifiers or saved prompts. Rare combinations may still identify you. Canceling cannot recall a request already sent.")
            Text(run.usage).font(.callout).foregroundStyle(.secondary)
            Text("Patterns seen in at least two messages").font(.headline)
            Text(run.dataPreview).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
        }
    }

    private func preparePreview() {
        error = ""
        run = nil
        do { run = try scan?.preview(local: local) }
        catch { self.error = "Unable to prepare a safe preview. Check the account and provider settings." }
    }

    @ViewBuilder private var running: some View {
        if let run {
            VStack(alignment: .leading, spacing: 12) {
                if error.isEmpty {
                    ProgressView("Analyzing counts with \(run.recipient)…")
                    Text("One synthesis request. Cancel to stop waiting and discard the result.")
                }
                if let scan { coverage(scan.coverage) }
            }.task {
                do {
                    let result = try await client.confirmProfile(run)
                    try Task.checkCancellation()
                    proposal = result
                    text = result.text
                    step = .review
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = run.failureMessage(error) + " No profile changed."
                }
            }
        }
    }

    @ViewBuilder private var review: some View {
        Text(kind == .writing ? "Write Like Me guide" : "Mailbox context").font(.headline)
        Text("Edit the proposal here. You can still change it in Settings before saving the account.")
        TextEditor(text: $text).font(.body).frame(height: 154).padding(6)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.tertiary))
            .accessibilityLabel("Editable profile")
        Text("\(text.count) / \(AccountSettings.basePromptLimit) characters").font(.caption)
        if let proposal, !proposal.examples.isEmpty {
            Text("Synthetic examples from the original guide").font(.headline)
            Text("These examples stay unchanged as you edit. They are never saved or sent as replies.")
                .font(.callout).foregroundStyle(.secondary)
            Grid(alignment: .topLeading, horizontalSpacing: 20, verticalSpacing: 12) {
                GridRow { Text("Brief").bold(); Text("Suggested wording").bold() }
                ForEach(proposal.examples, id: \.brief) { example in
                    GridRow {
                        Text(example.brief).frame(width: 205, alignment: .leading)
                        Text(example.reply).textSelection(.enabled)
                    }
                }
            }
        }
    }
}

private struct DiagnosticLogView: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [MailDiagnosticEntry] = []
    @State private var loading = true
    @State private var readFailed = false
    @State private var errorsOnly = false

    @State private var limit = 500
    @State private var hasMore = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Diagnostic Log").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Activity and errors from the last 48 hours on this Mac.")
                .foregroundStyle(.secondary)
            HStack {
                Toggle("Errors only", isOn: $errorsOnly)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await refresh() }
                }.disabled(loading)
                Button("Copy Visible Log", systemImage: "doc.on.doc") {
                    let text = entries.map { entry in
                        [entry.date.ISO8601Format(), entry.level, entry.source, entry.event, entry.detail]
                            .joined(separator: "  ")
                    }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }.disabled(entries.isEmpty)
            }
            if readFailed {
                ContentUnavailableView("Couldn’t read the diagnostic log", systemImage: "exclamationmark.triangle")
            } else if loading && entries.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                ContentUnavailableView(errorsOnly ? "No recorded errors" : "No recent activity", systemImage: "clock")
            } else {
                List(entries) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(entry.date.formatted(date: .abbreviated, time: .standard)).monospacedDigit()
                            Text(entry.source)
                            Text(entry.level).foregroundStyle(entry.level == "Error" ? Color.red : Color.secondary)
                        }.font(.caption).foregroundStyle(.secondary)
                        Text(entry.event).fontWeight(.medium)
                        if !entry.detail.isEmpty { Text(entry.detail).font(.callout).textSelection(.enabled) }
                    }.padding(.vertical, 3)
                }
                if hasMore { Button("Show Earlier Entries") { limit += 500 } }
            }
        }
        .padding(20).frame(width: 650, height: 480)
        .task(id: "\(errorsOnly)-\(limit)") {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        do {
            let filter = errorsOnly, requested = limit
            let rows = try await client.recentDiagnostics(errorsOnly: filter, limit: requested + 1)
            guard !Task.isCancelled, filter == errorsOnly, requested == limit else { return }
            hasMore = rows.count > requested
            entries = Array(rows.prefix(requested))
            readFailed = false
        } catch {
            entries = []
            readFailed = true
        }
    }
}

/// The owner creates each capability in the foreground. An MCP request cannot grant itself access.
private struct DotAccessSettings: View {
    @EnvironmentObject private var client: MailClient
    @State private var key = ""
    @State private var audience = ""
    @State private var exclusive = false
    @State private var approving: AccountMailbox?
    @State private var error = ""
    @State private var busy = false

    var body: some View {
        Form {
            Section("About Assistant Access") {
                Text("Connect a compatible assistant to see what’s new and what needs a reply. Access is off by default and granted one account at a time.")
                Text("Choose Allow next to an account, then add the access key to your client’s private settings. Keep Daymail open on this Mac. You can revoke access here at any time.")
                Text("The client receives short summaries and reply status for eligible new mail, not full emails or attachments. Your client may share those summaries outside this Mac. It cannot send, move or delete mail.")
                    .foregroundStyle(.secondary)
                DisclosureGroup("MCP client setup") {
                    Text("This is a local connection, not a cloud sign-in. On this Mac, add the Daymail adapter to a client that supports local MCP servers. Run it with Python 3 and give only that process the access key through the private DAYMAIL_ACCESS environment variable. The adapter and setup guide are in scripts/assistant-access in the Daymail repository.")
                }
            }
            Section("Mail accounts") {
                ForEach(client.state.accounts) { account in
                    LabeledContent {
                        if client.dotAccess.accounts.contains(account.id) {
                            Text(client.dotAccess.exclusive.contains(account.id) ? "Exclusive" : "Read only")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Revoke", role: .destructive) {
                                run("Daymail couldn’t finish revoking this account. Try Revoke again.") {
                                    try await client.revokeDotAccess(accountID: account.id)
                                    return ""
                                }
                            }
                        } else {
                            Button("Allow…") { approving = account }
                        }
                    } label: { Text(account.settings.address) }
                }
                Text("Read-only access keeps your notification settings. The feed starts with new arrivals after the next inbox check.")
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("Optional alert test") {
                    Text("This is a dry run. No assistant notifications are delivered. Leave this option off for read-only access.")
                        .font(.caption).foregroundStyle(.secondary)
                    if MailNotificationSettings.shared.enabled {
                        Text("Daymail notifications are on. Read-only access is available.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Toggle("This mailbox is excluded from Gmail alerts", isOn: $exclusive)
                    }
                }
                if client.dotAccess.listenerUnavailable {
                    Text("The local reader is unavailable. Reopen Daymail to retry.").foregroundStyle(.orange)
                }
            }
            if !key.isEmpty {
                Section("Private access key") {
                    Text("Store this key in the local client’s secret settings. Anyone with the key on this Mac can use its grant. Never paste it into chat.")
                    Text(verbatim: key).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Button("Hide key") { key = "" }
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if let selected = client.state.selected, client.dotAccess.accounts.contains(selected.accountID) {
                Section("Selected message") {
                    Text(verbatim: selected.subject).lineLimit(2)
                    Text("A separate five-minute key covers this eligible message and its current thread status. Each new key replaces the previous selection grant.")
                    Button("Allow this brief for five minutes") {
                        run("Daymail couldn’t check this brief. Select the message again and retry.") {
                            try await client.grantDotSelection(anchor: selected.id)
                        }
                    }
                    TextField("Intended audience for a local draft", text: $audience)
                    Button("Allow one draft proposal for five minutes") {
                        let recipient = audience
                        run("Daymail couldn’t authorize a draft. Select the message again and retry.") {
                            try await client.grantDotSelection(anchor: selected.id, draftAudience: recipient)
                        }
                    }.disabled(audience.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel selection access") { key = ""; client.cancelDotSession() }
                }
            }
            if let draft = client.dotAccess.pending {
                Section("Review draft for \(draft.audience)") {
                    Text(verbatim: draft.text).textSelection(.enabled)
                    Text("Saving keeps this text only in this section. It cannot enter the outbox or sync to Drafts.")
                    Button("Save on this Mac") {
                        run("Draft not saved. Check the selected message and request a fresh proposal if it changed or expired.") {
                            try await client.approveDotDraft(draft)
                            return ""
                        }
                    }
                    Button("Reject", role: .destructive) { key = ""; client.cancelDotSession() }
                }
            }
            ForEach(client.dotAccess.saved) { draft in
                Section("Local draft for \(draft.audience)") {
                    Text(verbatim: draft.text).textSelection(.enabled)
                    Button("Discard local text", role: .destructive) {
                        run("Daymail couldn’t discard the local draft. Try again.") {
                            try await client.discardLocalDotDraft(draft.id)
                            return ""
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .onDisappear { key = ""; exclusive = false }
        .confirmationDialog("Allow this account’s new-mail feed?", isPresented: Binding(
            get: { approving != nil }, set: { if !$0 { approving = nil } }), presenting: approving) { account in
            Button("Allow for this account") {
                let owner = exclusive
                exclusive = false
                run("Daymail couldn’t save access for this account. Reopen Daymail and try again.") {
                    try await client.grantDotFeed(accountID: account.id, exclusive: owner)
                }
            }
        } message: { account in
            Text("Allow the new-mail feed for \(account.settings.address)? Local summaries can contain private information. Revoke access here at any time.")
        }
    }

    private func run(_ failure: String, _ operation: @escaping @MainActor () async throws -> String) {
        guard !busy else { return }
        busy = true
        key = ""
        error = ""
        Task {
            defer { busy = false }
            do { key = try await operation() }
            catch let issue as AssistantAccessIssue { self.error = issue.message }
            catch { self.error = failure }
        }
    }
}
