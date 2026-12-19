import SwiftUI
import AppKit
import DaymailBridge
import DaymailAlertSupport
import UserNotifications

@MainActor
final class DaymailDelegate: NSObject, ObservableObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let previewLaunch = CommandLine.arguments.contains("--daymail-alert-preview")
        || ProcessInfo.processInfo.environment["DAYMAIL_ALERT_LAUNCH"] == "1"
    private var client: MailClient?
    private var desk: Desk?
    private var openMail: (() -> Void)?
    private var pendingLegacyID: String?
    private var finishedLaunching = false
    @Published private var openedMain = false
    @Published private(set) var updates: SoftwareUpdates?
    var previewOnly: Bool { previewLaunch && !openedMain }

    func configure(client: MailClient, desk: Desk, openMail: @escaping () -> Void) {
        let first = self.client == nil
        self.client = client
        self.desk = desk
        self.openMail = openMail
        if first && finishedLaunching { start() }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if previewOnly {
            NSApp.setActivationPolicy(.accessory)
            // AppKit may restore windows before SwiftUI applies the scene's launch behavior.
            for name in [NSWindow.didBecomeMainNotification, NSWindow.didChangeOcclusionStateNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowBecameVisible(_:)),
                                                       name: name, object: nil)
            }
        }
        UNUserNotificationCenter.current().delegate = self
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(receivePreview),
            name: MailAlertService.previewChanged, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        finishedLaunching = true
        if previewOnly {
            for window in NSApp.windows { hideRestoredWindow(window) }
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
            startUpdates()
        }
        start()
    }

    @objc private func windowBecameVisible(_ event: Notification) {
        if let window = event.object as? NSWindow { hideRestoredWindow(window) }
    }

    private func hideRestoredWindow(_ window: NSWindow) {
        guard previewOnly, window.isVisible, window.level == .normal, window.sheetParent == nil else { return }
        window.orderOut(nil)
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { !previewOnly }

    private func start() {
        guard let client else { return }
        receivePreview()
        Task {
            do { try await client.perform(.start) }
            catch { desk?.failure = error.localizedDescription; return }
            await MailNotificationSettings.shared.prepare(client: client, requestPermission: !previewLaunch)
        }
    }

    @objc private func receivePreview() {
        guard finishedLaunching, let client, let desk else { return }
        let target = MailAlertService.peekPreview()
        guard let id = target?.id ?? pendingLegacyID else { return }
        pendingLegacyID = nil
        if let target, let url = target.composeURL, let draft = ComposeDraft(mailURL: url, accountID: target.accountID) {
            MiniMailPanel.shared.dismiss()
            presentMain()
            Task {
                do {
                    try await client.perform(.start)
                    guard desk.account(target.accountID) != nil else {
                        desk.failure = "The account for this email is no longer available."
                        return
                    }
                    desk.compose(draft)
                } catch { desk.failure = error.localizedDescription }
            }
        } else if target?.openFull == true {
            MiniMailPanel.shared.dismiss()
            desk.showNotificationMessage(id)
            presentMain()
        } else {
            MiniMailPanel.shared.show(id: id, accountID: target?.accountID, client: client, composeInDaymail: { draft in
                self.presentMain()
                desk.compose(draft)
            }, seeInDaymail: { id in
                desk.showNotificationMessage(id)
                self.presentMain()
            })
        }
        if let target { MailAlertService.consumePreview(target) }
    }

    private func presentMain() {
        openedMain = true
        NSApp.setActivationPolicy(.regular)
        openMail?()
        NSApp.activate()
        startUpdates()
    }

    private func startUpdates() {
        guard updates == nil, !previewOnly, !MailAlertService.isolated,
              Bundle.main.object(forInfoDictionaryKey: "DaymailDistributionBuild") as? Bool == true else { return }
        updates = SoftwareUpdates()
    }

    // Older versions used the local message UUID as the entire notification payload.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let id = response.notification.request.identifier
        guard UUID(uuidString: id) != nil else { return }
        await MainActor.run {
            self.pendingLegacyID = id
            self.receivePreview()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if previewOnly {
            // Only a later LaunchServices reopen (Dock/Finder) promotes a preview-only process.
            guard finishedLaunching,
                  NSAppleEventManager.shared().currentAppleEvent?.eventID == kAEReopenApplication else { return false }
            presentMain()
            return false
        }
        if !flag { presentMain(); return false }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard updates?.installing == true, case .compose = desk?.sheet else { return .terminateNow }
        // The live editor may still have unsaved changes or a send in flight.
        let alert = NSAlert()
        alert.messageText = "Finish your message before updating Daymail"
        alert.informativeText = "Send your message or save and close the draft, then quit Daymail to install the update."
        alert.addButton(withTitle: "Return to Message")
        alert.runModal()
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        if updates?.installing == true { MailAlertService.stopForAppUpdate() }
        client?.flushDiagnostics()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct DaymailApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(DaymailDelegate.self) private var delegate
    @StateObject private var client: MailClient
    @StateObject private var desk: Desk

    init() {
        let client: MailClient
        if MailAlertService.isolated {
            client = MailClient(directory: MailAlertService.dataDirectory)
        } else {
            client = MailClient()
        }
        MailNotificationSettings.shared.attach(to: client)
        _client = StateObject(wrappedValue: client)
        _desk = StateObject(wrappedValue: Desk(client: client))
    }

    var body: some Scene {
        let _ = delegate.configure(client: client, desk: desk, openMail: { openWindow(id: "mail") })
        Window("Daymail", id: "mail") {
            if !delegate.previewOnly {
                Workspace()
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if let updates = delegate.updates { UpdateNotice(updates: updates) }
                    }
                    .environmentObject(client)
                    .environmentObject(desk)
                    .frame(minWidth: 950, minHeight: 590)
                    .onOpenURL { desk.openMailURL($0) }
            }
        }
        .defaultLaunchBehavior(delegate.previewLaunch ? .suppressed : .automatic)
        .restorationBehavior(delegate.previewLaunch ? .disabled : .automatic)
        .defaultSize(width: 1240, height: 790)
        .commands {
            CommandGroup(after: .appInfo) {
                if let updates = delegate.updates { CheckForUpdatesButton(updates: updates) }
            }
            CommandGroup(after: .help) {
                Button("Welcome to Daymail…") {
                    openWindow(id: "mail")
                    desk.sheet = .welcome
                }
                .disabled(desk.starting || desk.sheet != nil)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Message") { desk.compose() }.keyboardShortcut("n")
            }
            CommandMenu("Mailbox") {
                Button("Get Mail") { Task { await desk.sync() } }.keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(desk.syncing || client.state.accounts.isEmpty)
                Button("Find Messages") { NotificationCenter.default.post(name: .focusMailSearch, object: nil) }.keyboardShortcut("f")
                Divider()
                ForEach(Array([Destination.mail(.attention), .mail(.inbox), .mail(.review)].enumerated()), id: \.offset) { index, destination in
                    Button(destination.title) {
                        if destination == .mail(.inbox) { desk.openInbox(.inbox) } else { desk.location = destination }
                    }.keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
                Divider()
                Button("Filing Rules…") {
                    openWindow(id: "mail")
                    desk.showFilingSuggestions(account: nil)
                }
            }
        }
        Settings {
            Preferences(updates: delegate.updates)
                .environmentObject(client)
                .environmentObject(desk)
        }
        .restorationBehavior(delegate.previewLaunch ? .disabled : .automatic)
    }
}
