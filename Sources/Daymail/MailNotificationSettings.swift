import AppKit
import DaymailAlertSupport
import DaymailBridge
import ServiceManagement
import SwiftUI

@MainActor
final class MailNotificationSettings: ObservableObject {
    static let shared = MailNotificationSettings()
    @Published private(set) var permission = "Not checked"
    @Published private(set) var banners = "Not checked"
    @Published private(set) var background = "Off"
    @Published private(set) var problem: String?
    @Published private(set) var registrationProblem: String?
    @Published private(set) var blockedAccounts: [String] = []
    private let loginItem = SMAppService.loginItem(identifier: MailAlertService.id)
    private var lease: (foreground: AlertStoreLease, store: AlertStoreLease)?
    private var connection: Task<AlertServiceReply, Error>?
    private var registrationInProgress = false
    private let defaults = MailAlertService.defaults
    private var isolated: Bool { MailAlertService.isolated }

    var enabled: Bool { defaults.bool(forKey: MailAlertService.enabledKey) }
    var mode: MailAlertMode? {
        guard enabled else { return nil }
        return defaults.string(forKey: MailAlertService.modeKey) == "important" ? .important : .all
    }
    var afterQuit: Bool { defaults.object(forKey: MailAlertService.backgroundKey) as? Bool ?? true }

    func attach(to client: MailClient) {
        client.beforeOpeningStore = { [weak self] in try await self?.acquireStore() }
        client.configureAlerts(mode: { [weak self] in self?.mode }, deliver: { [weak self, weak client] event in
            guard let self, let client else { throw CancellationError() }
            do {
                _ = try await self.connect()
                guard let latest = try await client.eligibleMailAlert(id: event.id, accountID: event.accountID)
                else { throw CancellationError() }
                _ = try await MailAlertService.request(.send(AlertEnvelope(id: latest.id, accountID: latest.accountID,
                                                                          sender: latest.sender, subject: latest.subject)))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                self.problem = error.localizedDescription
                throw error
            }
        })
    }

    private func acquireStore() async throws {
        guard lease == nil else { return }
        let directory = MailAlertService.dataDirectory
        let deadline = ContinuousClock.now + .seconds(10)
        let busy = AlertServiceError("The mail library is still in use. Close the other copy of Daymail and reopen this one.")
        // Only one foreground launch can request a handoff. Keep both locks
        // until process exit, including when the last window closes.
        var claim = try AlertStoreLease.claimForeground(in: directory)
        while claim == nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            claim = try AlertStoreLease.claimForeground(in: directory)
        }
        guard let claim else { throw busy }
        var store = try AlertStoreLease.acquire(in: directory)
        if store == nil {
            // Give current helpers a full supervision interval to see the claim.
            var checkLegacy = ContinuousClock.now + .milliseconds(2500)
            _ = try? await MailAlertService.request(.yieldWorker)
            while store == nil && .now < deadline {
                if .now >= checkLegacy {
                    if let old = await MailAlertService.otherInstallationService(requireWorker: true) {
                        old.terminate()
                        checkLegacy = deadline
                    } else {
                        // The worker listener starts after the library opens.
                        checkLegacy = .now + .seconds(1)
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
                store = try AlertStoreLease.acquire(in: directory)
            }
        }
        guard let store else { throw busy }
        lease = (claim, store)
    }

    func prepare(client: MailClient, requestPermission: Bool) async {
        guard enabled else { return }
        // Persist the migration default so the separate helper can read it after the main app exits.
        if defaults.object(forKey: MailAlertService.backgroundKey) == nil {
            defaults.set(true, forKey: MailAlertService.backgroundKey)
        }
        await updateRegistration()
        do {
            var status = try await connect()
            if requestPermission && status.authorization == "notDetermined" {
                status = try await MailAlertService.request(.authorize)
            }
            apply(status)
            if requestPermission && afterQuit && !client.state.accounts.isEmpty &&
                !defaults.bool(forKey: "Daymail.alerts.checkedServiceAccess") {
                await checkAccountAccess(client)
                defaults.set(true, forKey: "Daymail.alerts.checkedServiceAccess")
            }
        } catch { problem = error.localizedDescription }
    }

    func refresh() async {
        describeRegistration()
        guard enabled else { return }
        await checkStatus()
    }

    func checkStatus() async {
        do { apply(try await connect()) }
        catch { problem = error.localizedDescription }
    }

    func setEnabled(_ value: Bool, client: MailClient) async {
        defaults.set(value, forKey: MailAlertService.enabledKey)
        if value { await prepare(client: client, requestPermission: true) }
        else {
            var failure: String?
            do { try await client.discardPendingMailAlerts() } catch { failure = error.localizedDescription }
            await updateRegistration()
            permission = "Off"
            banners = "Off"
            problem = failure
        }
    }

    func setAfterQuit(_ value: Bool, client: MailClient) async {
        defaults.set(value, forKey: MailAlertService.backgroundKey)
        await updateRegistration()
        await refresh()
        if value { await checkAccountAccess(client) }
    }

    func checkAccountAccess(_ client: MailClient) async {
        guard enabled, !isolated else { return }
        do {
            _ = try await connect()
            let accounts = client.state.accounts.map { AlertAccountAccess(id: $0.id, appleMailID: $0.settings.appleMailAccountID) }
            apply(try await MailAlertService.request(.preflight(accounts)))
        } catch { problem = error.localizedDescription }
    }

    func requestPermission() async {
        do {
            _ = try await connect()
            apply(try await MailAlertService.request(.authorize))
        } catch { problem = error.localizedDescription }
    }

    func sendTest() async {
        do {
            let current = try await connect()
            if current.authorization == "notDetermined" {
                apply(try await MailAlertService.request(.authorize))
            }
            apply(try await MailAlertService.request(.test))
        } catch { problem = error.localizedDescription }
    }

    private func describeRegistration() {
        guard enabled && afterQuit else { background = "Off"; return }
        if isolated { background = "Current session only"; return }
        switch loginItem.status {
        case .enabled: background = "Enabled"
        case .requiresApproval: background = "Requires approval in Login Items"
        case .notFound: background = "Mail service unavailable"
        default: background = "Not registered"
        }
    }

    private func updateRegistration() async {
        guard !registrationInProgress, !isolated else { return }
        registrationInProgress = true
        defer { registrationInProgress = false; describeRegistration() }
        registrationProblem = nil
        do {
            if enabled && afterQuit {
                if loginItem.status == .notRegistered || loginItem.status == .notFound { try loginItem.register() }
            } else {
                _ = try? await MailAlertService.request(.setBackgroundAllowed(false))
                if loginItem.status == .enabled || loginItem.status == .requiresApproval { try await loginItem.unregister() }
            }
        } catch { registrationProblem = "macOS couldn’t register the mail service. " + error.localizedDescription }
    }

    private func connect() async throws -> AlertServiceReply {
        if let connection { return try await connection.value }
        let task = Task { @MainActor in
            let backgroundAllowed = !isolated && enabled && afterQuit && loginItem.status == .enabled
            if (try? await MailAlertService.request(.status)) == nil {
                // We can win the store before the old helper releases its listener.
                if lease != nil, let old = await MailAlertService.otherInstallationService(requireWorker: false) {
                    for _ in 0..<25 where !old.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
                    if !old.isTerminated {
                        old.terminate()
                        for _ in 0..<20 where !old.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
                    }
                }
                let url = MailAlertService.helperApplication
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                configuration.createsNewApplicationInstance = true
                configuration.addsToRecentItems = false
                var environment = [String: String]()
                var arguments = [String]()
                if !backgroundAllowed {
                    arguments.append("--daymail-alert-foreground-only")
                    environment["DAYMAIL_ALERT_FOREGROUND_ONLY"] = "1"
                }
                if isolated {
                    let pid = String(ProcessInfo.processInfo.processIdentifier)
                    arguments += ["--daymail-data-directory", MailAlertService.dataDirectory.path,
                                  "--daymail-alert-main-pid", pid]
                    environment["DAYMAIL_DATA_DIRECTORY"] = MailAlertService.dataDirectory.path
                    environment["DAYMAIL_ALERT_MAIN_PID"] = pid
                }
                configuration.arguments = arguments
                configuration.environment = environment
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                for _ in 0..<40 {
                    if (try? await MailAlertService.request(.status)) != nil { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            return try await MailAlertService.request(.setBackgroundAllowed(backgroundAllowed))
        }
        connection = task
        defer { connection = nil }
        return try await task.value
    }

    private func apply(_ reply: AlertServiceReply) {
        switch reply.authorization {
        case "authorized": permission = "Allowed"
        case "provisional": permission = "Delivered quietly"
        case "notDetermined": permission = "Permission needed"
        case "denied": permission = "Denied"
        default: permission = "Unavailable"
        }
        banners = reply.alertsEnabled ? reply.alertStyle.capitalized : "Off"
        problem = reply.workerProblem
        blockedAccounts = reply.blockedAccountIDs
        describeRegistration()
    }
}

struct MailNotificationControls: View {
    @EnvironmentObject private var client: MailClient
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var settings = MailNotificationSettings.shared
    @AppStorage(MailAlertService.enabledKey, store: MailAlertService.defaults) private var enabled = false
    @AppStorage(MailAlertService.modeKey, store: MailAlertService.defaults) private var mode = "all"
    @AppStorage(MailAlertService.backgroundKey, store: MailAlertService.defaults) private var afterQuit = true
    @State private var changing = false
    @State private var checkedStatus = false

    var body: some View {
        Toggle("Mail notifications", isOn: Binding(get: { enabled }, set: { value in
            enabled = value
            perform { await settings.setEnabled(value, client: client) }
        })).disabled(changing)
            .task { await settings.refresh() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await settings.refresh() } } }
        if enabled {
            Picker("Notify me about", selection: $mode) {
                Text("All new inbox mail").tag("all")
                Text("Important or actionable only").tag("important")
            }
            if mode == "important" && !client.state.modelInstalled {
                Text("Important-only alerts wait for triage. Install the local model in Intelligence to assess new mail.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Keep checking after Quit", isOn: Binding(get: { afterQuit }, set: { value in
                afterQuit = value
                perform { await settings.setAfterQuit(value, client: client) }
            })).disabled(changing)
            LabeledContent("After-Quit service", value: settings.background)
            if let issue = settings.registrationProblem {
                Text(issue).font(.caption).textSelection(.enabled)
            }
            if afterQuit {
                HStack {
                    Button("Check Account Access") { perform { await settings.checkAccountAccess(client) } }
                    Button("Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }.disabled(changing)
            }
        }
        if enabled || checkedStatus {
            LabeledContent("Notification permission", value: settings.permission)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("notification.permissionStatus")
                .accessibilityValue(settings.permission)
            LabeledContent("Alert style", value: settings.banners)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("notification.alertStyle")
                .accessibilityValue(settings.banners)
        }
        HStack {
            Button("Send Test Notification") { perform { await settings.sendTest() } }
            Button("Check Notification Status") {
                checkedStatus = true
                perform { await settings.checkStatus() }
            }
            if enabled && settings.permission == "Permission needed" {
                Button("Allow Notifications…") { perform { await settings.requestPermission() } }
            } else {
                Button("Notification Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }.disabled(changing)
        if let problem = settings.problem { Text(problem).font(.caption).textSelection(.enabled) }
        if enabled && !settings.blockedAccounts.isEmpty {
            ForEach(client.state.accounts.filter { settings.blockedAccounts.contains($0.id) }) { account in
                Label(account.settings.name.isEmpty ? account.settings.address : account.settings.name,
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
            }
        }
    }

    private func perform(_ action: @escaping @MainActor () async -> Void) {
        changing = true
        Task { await action(); changing = false }
    }
}
