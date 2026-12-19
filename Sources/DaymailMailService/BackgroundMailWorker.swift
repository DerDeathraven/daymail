import AppKit
import Carbon
import Darwin
import DaymailAlertSupport
import DaymailBridge
import MailTransportKit
import Security

@MainActor
enum BackgroundMailWorker {
    private static let automationCheckedKey = "verifiedAppleMailAutomation"
    private static var nextMailLaunch = Date.distantPast
    static func run() -> Never {
        // This subprocess never presents Keychain prompts while the owner is away.
        _ = SecKeychainSetUserInteractionAllowed(false)
        let directory = MailAlertService.dataDirectory
        let client = MailClient(directory: directory)
        Thread.detachNewThread {
            // The supervisor owns the only write end. Normal handoff, death, or logout
            // closes it. Exiting releases the advisory lock and SQLite transactions.
            var byte: UInt8 = 0
            while Darwin.read(STDIN_FILENO, &byte, 1) == -1 && errno == EINTR {}
            client.flushDiagnostics()
            _exit(EXIT_SUCCESS)
        }
        let lease: AlertStoreLease
        do {
            guard let acquired = try AlertStoreLease.acquire(in: directory) else { exit(EXIT_SUCCESS) }
            lease = acquired
        } catch { exit(EXIT_FAILURE) }
        client.configureAlerts(mode: {
            let prefs = MailAlertService.defaults
            guard prefs.bool(forKey: MailAlertService.enabledKey) else { return nil }
            return prefs.string(forKey: MailAlertService.modeKey).flatMap(MailAlertMode.init(rawValue:)) ?? .all
        }, deliver: { event in
            _ = try await MailAlertService.request(.send(AlertEnvelope(
                id: event.id, accountID: event.accountID, sender: event.sender, subject: event.subject
            )))
        })
        Task {
            do {
                try await client.startAlertWorker(mayCheckAppleMail: allowsAppleMail)
                try AlertServiceListener.start(worker: true) { command in
                    await answerPreview(command, client: client)
                }
                var lastProblem: String?
                while true {
                    let hasIssue = client.state.accountSync.values.contains { $0.issue != nil }
                    let problem = hasIssue ? "Background mail could not check an account or deliver its alert. Open Daymail and check account access in Settings." : nil
                    if lastProblem != problem {
                        _ = try? await MailAlertService.request(.workerStatus(problem))
                        lastProblem = problem
                    }
                    try await Task.sleep(for: .seconds(5))
                }
            } catch {
                client.flushDiagnostics()
                exit(EXIT_FAILURE)
            }
        }
        withExtendedLifetime((lease, client)) { dispatchMain() }
    }

    private static func answerPreview(_ command: AlertServiceCommand, client: MailClient) async -> AlertServiceReply {
        var reply = AlertServiceReply()
        do {
            switch command {
            case .status: break
            case .loadPreview(let target):
                let message = try await client.notificationPreview(target.id, accountID: target.accountID)
                reply.previewData = try JSONEncoder().encode(message)
            case .refreshPreview(let previous):
                let header = try JSONDecoder().decode(MessageItem.self, from: previous)
                if let current = try await client.refreshedNotificationPreview(header) {
                    reply.previewData = try JSONEncoder().encode(current)
                }
            case .confirmPreviewLink(let target):
                reply.confirmLink = try await client.notificationLinkNeedsConfirmation(target.id, accountID: target.accountID)
            default:
                throw AlertServiceError("Unsupported background mail request.")
            }
        } catch { reply.error = error.localizedDescription }
        return reply
    }

    private static func allowsAppleMail() -> Bool {
        // The nonprompting permission API needs a running target. If Mail was quit
        // after setup, start it quietly, then recheck on the next polling pass.
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty {
            if MailAlertService.helperDefaults.bool(forKey: automationCheckedKey), Date.now >= nextMailLaunch,
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") {
                nextMailLaunch = Date.now.addingTimeInterval(60)
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.hides = true
                config.addsToRecentItems = false
                Task { _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config) }
            }
            return false
        }
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.mail")
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr
    }

    /// Called only by the explicit access check in the main app. All credential and
    /// automation checks execute under the helper’s own security identity.
    static func checkAccess(_ accounts: [AlertAccountAccess]) async -> (String?, [String]) {
        var problems: [String] = []
        var unavailable: [String] = []
        let linked = accounts.filter { $0.appleMailID != nil }
        if !linked.isEmpty {
            do {
                let found = try await AppleMailTransport.discoverAccounts()
                MailAlertService.helperDefaults.set(true, forKey: automationCheckedKey)
                let discovered = Set(found.map(\.id))
                let missing = linked.filter { !discovered.contains($0.appleMailID ?? "") }
                if !missing.isEmpty {
                    unavailable += missing.map(\.id)
                    problems.append("An Apple Mail account is unavailable. Reconnect it in Daymail Settings.")
                }
            } catch {
                MailAlertService.helperDefaults.set(false, forKey: automationCheckedKey)
                unavailable += linked.map(\.id)
                problems.append("Allow Daymail Mail Service to control Mail in System Settings → Privacy & Security → Automation, then check again.")
            }
        }
        let imap = accounts.filter { $0.appleMailID == nil }
        let blocked = await Task.detached {
            imap.filter { item in
                guard let id = UUID(uuidString: item.id) else { return true }
                return (try? MailCredentials.get(for: id)) == nil
            }.map(\.id)
        }.value
        if !blocked.isEmpty {
            unavailable += blocked
            problems.append("Unlock the login keychain and allow Daymail Mail Service to read your IMAP password. If it is missing, save the password in account settings and check again.")
        }
        return (problems.isEmpty ? nil : problems.joined(separator: " "), unavailable)
    }
}
