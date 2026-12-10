import AppKit
import DaymailBridge
import SwiftUI

struct WelcomeGuide: View {
    enum Step { case welcome, checks }

    @EnvironmentObject private var client: MailClient
    @Environment(\.dismiss) private var dismiss
    @State private var step: Step
    private enum AccountSetup { case appleMail, manual(AccountSettings) }
    @State private var accountSetup: AccountSetup?
    @State private var showingSync = false
    @State private var closing = false
    @State private var error: String?

    init(initialStep: Step = .welcome) {
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        Group {
            switch accountSetup {
            case .appleMail: AppleMailAccountPicker { accountSetup = nil }
            case .manual(let account): AccountEditor(settings: account) { accountSetup = nil }
            case nil: guide
            }
        }
        .interactiveDismissDisabled(client.state.shouldShowWelcome)
    }

    private var guide: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: step == .welcome ? "tray.and.arrow.down.fill" : "checklist")
                            .font(.largeTitle).foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        Text(step == .welcome ? "Welcome to Daymail" : "Check your setup")
                            .font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        Text(step == .welcome
                             ? "Connect a mailbox, then check the tools for newsletters and on-device mail analysis."
                             : "See which tools are ready on this Mac. You can revisit these checks from the Help menu.")
                            .foregroundStyle(.secondary)
                    }
                    if step == .welcome { accounts } else {
                        UnsubscribeSetupCheck()
                        Divider()
                        LocalModelSetup()
                        SettingsLink {
                            Label("Settings for API access, notifications, and launch at login…", systemImage: "gearshape")
                        }.buttonStyle(.link)
                    }
                    if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(28)
            }
            Divider()
            HStack {
                if step == .welcome {
                    Button("Set Up Later") { finish() }.keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("welcome.skip")
                    Spacer()
                    Button("Check My Setup") { step = .checks }
                        .keyboardShortcut(.defaultAction).accessibilityIdentifier("welcome.checks")
                } else {
                    Button("Back") { step = .welcome }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Done") { finish() }
                        .keyboardShortcut(.defaultAction).accessibilityIdentifier("welcome.done")
                }
            }.padding(.horizontal, 22).padding(.vertical, 14).disabled(closing)
        }
        .frame(width: 560, height: 480)
    }

    private var accounts: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !client.state.accounts.isEmpty {
                HStack {
                    Label(client.state.accounts.count == 1 ? "1 mailbox added" : "\(client.state.accounts.count) mailboxes added",
                          systemImage: "tray.full").font(.headline)
                    Button("View Mail Sync") { showingSync = true }
                        .popover(isPresented: $showingSync) { MailSyncDetails(client: client) }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Bring your accounts from Apple Mail").font(.headline)
                Text("Choose the accounts already signed in on this Mac. macOS will ask for permission to access Mail.")
                    .foregroundStyle(.secondary)
                Button("Choose Apple Mail Accounts…", systemImage: "tray.and.arrow.down") {
                    accountSetup = .appleMail
                }.accessibilityIdentifier("welcome.appleMail")
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Connect another mail provider").font(.headline)
                Text("Use your provider’s IMAP and SMTP settings to receive and send mail.")
                    .foregroundStyle(.secondary)
                Button("Add IMAP Account…", systemImage: "plus") {
                    accountSetup = .manual(AccountSettings())
                }.accessibilityIdentifier("welcome.imap")
            }
        }
    }

    private func finish() {
        guard !closing else { return }
        closing = true
        Task {
            defer { closing = false }
            do {
                if client.state.shouldShowWelcome { try await client.perform(.dismissWelcome) }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct UnsubscribeSetupCheck: View {
    @EnvironmentObject private var client: MailClient
    @State private var checkID = 0
    @StateObject private var session = UnsubscribeSetupSession()

    var body: some View {
        let browser = session.browser
        VStack(alignment: .leading, spacing: 10) {
            Text("Newsletter unsubscribe").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text("Email and verified one-click requests work without a browser. For other publishers, Daymail can open a private preference page.")
                .foregroundStyle(.secondary)
            Label(browser?.message ?? "Testing the private browser on a blank page…",
                  systemImage: browser.map { $0.isReady ? "checkmark.circle" : "exclamationmark.triangle" } ?? "globe")
                .accessibilityIdentifier("welcome.browserResult")
            if browser == .browserMissing {
                Link("Get Google Chrome…", destination: URL(string: "https://www.google.com/chrome/")!)
            } else if browser == .helperMissing {
                Link("Open Daymail Downloads…", destination: URL(string: "https://github.com/DerDeathraven/daymail/releases/latest")!)
            }
            Label(session.checking ? "Checking optional Codex automation…" : client.state.codexStatus,
                  systemImage: session.checking ? "gearshape" : (client.state.codexReady == true ? "checkmark.circle" : "info.circle"))
            Text("Codex can automate website steps. You can also finish them yourself in the private browser.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button(session.checking ? "Checking…" : "Check Again", systemImage: "arrow.clockwise") {
                    checkID += 1
                }.disabled(session.checking).accessibilityIdentifier("welcome.retry")
                if session.repairPrompt != nil {
                    Button(session.copied ? "Prompt Copied" : "Copy Repair Prompt", systemImage: session.copied ? "checkmark" : "document.on.document") {
                        session.copyRepairPrompt(to: .general)
                    }
                    .help("Paste the setup details into an agent of your choice.")
                    .accessibilityIdentifier("welcome.copyPrompt")
                }
            }
            if session.repairPrompt != nil {
                Text("Paste the repair prompt into the agent of your choice.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: checkID) { await session.check(using: client) }
    }
}

@MainActor
final class UnsubscribeSetupSession: ObservableObject {
    @Published private(set) var checking = true
    @Published private(set) var browser: UnsubscribeBrowserReadiness?
    @Published private(set) var repairPrompt: String?
    @Published private(set) var copied = false

    func check(using client: MailClient) async {
        checking = true
        copied = false
        browser = nil
        repairPrompt = nil
        async let codex: Void = client.refreshCodexStatus()
        let result = await client.checkUnsubscribeBrowser()
        if !Task.isCancelled { browser = result }
        await codex
        guard !Task.isCancelled else { return }
        var details = [browser?.repairPrompt].compactMap { $0 }
        if client.state.codexReady == false {
            details.append("Help me set up optional Codex CLI automation for newsletter preference pages in Daymail on macOS. \(client.state.codexStatus) Let me handle any interactive sign-in. Verify the setup with Check Again in Daymail. Keep my mail, account details, and publisher URLs private.")
        }
        repairPrompt = details.isEmpty ? nil : details.joined(separator: "\n\n")
        checking = false
    }

    func copyRepairPrompt(to pasteboard: NSPasteboard) {
        guard let repairPrompt else { return }
        pasteboard.clearContents()
        copied = pasteboard.setString(repairPrompt, forType: .string)
    }
}

private struct LocalModelSetup: View {
    @EnvironmentObject private var client: MailClient
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("On-device mail analysis").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text("The local model powers triage, summaries, and Ask Mail. Its download is about 2.3 GB.")
                .foregroundStyle(.secondary)
            Label(client.state.modelStatus, systemImage: client.state.modelInstalled ? "checkmark.circle" : "cpu")
            if !client.state.modelInstalled {
                Button(client.state.isInstallingModel ? "Downloading…" : "Download Local Model", systemImage: "arrow.down.circle") {
                    error = nil
                    Task {
                        do { try await client.perform(.installModel) }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(client.state.isInstallingModel)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }
    }
}
