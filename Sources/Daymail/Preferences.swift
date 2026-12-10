import SwiftUI
import ServiceManagement
import UserNotifications
import DaymailBridge

struct Preferences: View {
    @EnvironmentObject private var client: MailClient
    @EnvironmentObject private var desk: Desk
    @State private var editing: AccountSettings?
    @State private var choosingAppleMail = false
    @State private var budget = 10.0
    @State private var apiKey = ""
    @State private var cloudModel = ""
    @State private var message = ""
    @AppStorage("Daymail.alerts.enabled") private var alertsEnabled = false
    @State private var installing = false
    @State private var removeModel = false
    @State private var confirmClear = false
    @State private var removeKey = false
    @State private var checkingCodex = false
    @State private var launchAtLogin = false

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
                    Toggle("Notify for important, actionable messages", isOn: Binding(get: { alertsEnabled }, set: updateNotifications))
                    Toggle("Launch Daymail at login", isOn: Binding(get: { launchAtLogin }, set: updateLaunch))
                    Text("Closing the window keeps mail processing active. Quitting Daymail stops processing.")
                        .font(.caption).foregroundStyle(.secondary)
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
                        Button(installing ? "Installing…" : "Download Local Model") {
                            installing = true
                            Task { await run(.installModel); installing = false }
                        }.disabled(installing)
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
                    Text("Accounts using Codex send locally redacted material to OpenAI under your ChatGPT sign-in. Every reply suggestion and refinement uses Codex. Other tasks use it when local analysis is uncertain. Codex usage counts toward your plan’s limits.")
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
        }
        .frame(width: 580, height: 565)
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

    private func updateNotifications(_ enabled: Bool) {
        guard enabled else { alertsEnabled = false; return }
        Task {
            do {
                alertsEnabled = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                if !alertsEnabled { message = "Allow notifications for Daymail in System Settings to receive mail alerts." }
            } catch { message = error.localizedDescription }
        }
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
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(connecting != nil)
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
    init(settings: AccountSettings) { _settings = State(initialValue: settings) }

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
                        Text("Codex writes each suggested reply using locally anonymized context. Other tasks use Codex when local analysis is uncertain. Your ChatGPT plan’s usage limits apply.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Allow automatic filing for this account", isOn: $settings.automation)
                    if !client.state.evaluationStatus.isEmpty { Text(client.state.evaluationStatus).font(.caption).foregroundStyle(.secondary) }
                    TextField("Signature", text: $settings.signature, axis: .vertical).lineLimit(1...4)
                }
                AccountAIContext(settings: $settings)
            }.formStyle(.grouped)
            if !errorText.isEmpty { Text(errorText).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(.horizontal) }
            HStack {
                if existing { Button("Remove Account…", role: .destructive) { remove = true } }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save Account") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(saving || promptsTooLong || settings.address.isEmpty ||
                              (!linked && (settings.imapHost.isEmpty || settings.smtpHost.isEmpty
                               || (!existing && password.isEmpty) || !(1...65535).contains(settings.imapPort)
                               || !(1...65535).contains(settings.smtpPort))))
            }.padding()
        }.frame(width: 510, height: 620)
        .confirmationDialog("Remove this account from Daymail?", isPresented: $remove) {
            Button("Remove Account", role: .destructive) {
                Task {
                    do { try await client.perform(.removeAccount(settings.id)); dismiss() }
                    catch { errorText = error.localizedDescription }
                }
            }
        } message: { Text("Local settings and cached mail for this account will be removed. Mail on the server is kept.") }
    }

    private var promptsTooLong: Bool {
        [settings.summaryBasePrompt, settings.replyBasePrompt].compactMap { $0 }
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
            do { try await client.perform(.saveAccount(settings, password: password)); dismiss() }
            catch { errorText = error.localizedDescription; saving = false }
        }
    }
}

struct AccountAIContext: View {
    @Binding var settings: AccountSettings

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
        }
    }

    private func basePrompt(_ title: String, value: Binding<String?>, example: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            TextField(title, text: Binding(get: { value.wrappedValue ?? "" },
                                          set: { value.wrappedValue = $0.isEmpty ? nil : $0 }),
                      prompt: Text(example), axis: .vertical)
                .lineLimit(3...8).textFieldStyle(.roundedBorder)
                .labelsHidden().multilineTextAlignment(.leading)
                .accessibilityLabel(title)
            Text("\((value.wrappedValue ?? "").count) / \(AccountSettings.basePromptLimit) characters")
                .font(.caption).foregroundStyle((value.wrappedValue ?? "").count > AccountSettings.basePromptLimit ? Color.red : Color.secondary)
        }.padding(.vertical, 4)
    }

}
