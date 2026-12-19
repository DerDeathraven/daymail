import AppKit
import DaymailAlertSupport
import DaymailBridge
import MailStore
import MailTransportKit
import Security
import UserNotifications

@main
@MainActor
enum DaymailMailService {
    static func main() {
        if CommandLine.arguments.contains("--mail-worker") {
            BackgroundMailWorker.run()
        } else if CommandLine.arguments.contains("--notification-status") {
            runNotificationDiagnostic()
        } else {
            let app = NSApplication.shared
            let delegate = ServiceDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            withExtendedLifetime(delegate) { app.run() }
        }
    }

    /// Query the grant under the sender's actual signed identity. This path does not
    /// register a login item, request permission, open mail, or start a worker.
    private static func runNotificationDiagnostic() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let service = ServiceDelegate()
        Task {
            let status = await service.respond(to: .status)
            var report = NotificationDiagnostic(authorization: status.authorization, alertStyle: status.alertStyle,
                                                 alertsEnabled: status.alertsEnabled, soundEnabled: status.soundEnabled)
            if CommandLine.arguments.contains("--test-notification-if-authorized"),
               status.authorization == "authorized", status.alertsEnabled, status.alertStyle != "none" {
                let result = await service.respond(to: .test)
                report.error = result.error
                report.testSent = result.error == nil
                if report.testSent {
                    let identifier = "daymail.test." + MailAlertService.notificationScope
                    for _ in 0..<20 {
                        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
                        if delivered.contains(where: { $0.request.identifier == identifier }) {
                            report.testDelivered = true
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
            do {
                FileHandle.standardOutput.write(try JSONEncoder().encode(report))
                FileHandle.standardOutput.write(Data([10]))
                exit(report.error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
            } catch { exit(EXIT_FAILURE) }
        }
        app.run()
    }
}

private struct NotificationDiagnostic: Encodable {
    let authorization, alertStyle: String
    let alertsEnabled, soundEnabled: Bool
    var testSent = false
    var testDelivered = false
    var error: String?
}

@MainActor
private final class ServiceDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private let diagnostics = DiagnosticJournal(directory: MailAlertService.dataDirectory)
    private var worker: Process?
    private var control: Pipe?
    // Only the containing app can register this embedded login item. Remember its last
    // observed approval so a delivered alert can also launch a foreground-only helper.
    private static let approvalKey = "backgroundRegistrationApproved"
    private var allowedInBackground = !MailAlertService.foregroundOnly
        && MailAlertService.helperDefaults.bool(forKey: ServiceDelegate.approvalKey)
    private var idleExitAfter = Date.now.addingTimeInterval(8)
    private var handlingResponse = false
    private var suspensionUntil = Date.distantPast
    private var workerProblem: String?
    private var accessProblem: String?
    private var blockedAccountIDs: [String] = []
    private var sending: [String: Task<Void, Error>] = [:]
    private var workerPreview: AlertPreviewTarget?
    private var monitor: Task<Void, Never>?

    func applicationWillFinishLaunching(_ notification: Notification) {
        center.delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try AlertServiceListener.start { [weak self] command in
                guard let self else { return AlertServiceReply() }
                return await self.respond(to: command)
            }
        } catch {
            diagnostics.record(source: "Mail service", level: "Error", event: "Start listener", detail: "code=\((error as NSError).code)")
            NSApp.terminate(nil)
            return
        }
        monitor = Task {
            while !Task.isCancelled {
                supervise()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.cancel()
        stopWorker()
        diagnostics.flush()
    }

    private var mainRunning: Bool {
        let path = MailAlertService.containingApplication.resolvingSymlinksInPath().standardizedFileURL.path
        let fixturePID = MailAlertService.fixtureMainPID
        return NSRunningApplication.runningApplications(withBundleIdentifier: MailAlertService.mainID).contains {
            !$0.isTerminated && (!MailAlertService.isolated || fixturePID == nil || fixturePID == $0.processIdentifier)
                && $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == path
        }
    }

    private func supervise() {
        let prefs = MailAlertService.defaults
        let enabled = prefs.bool(forKey: MailAlertService.enabledKey)
        let background = prefs.object(forKey: MailAlertService.backgroundKey) as? Bool ?? true
        let foreground = mainRunning
        // Spotlight can reopen another installation. Its signed IPC cannot talk
        // to us. Yield the store and listener so its own helper can take over.
        if !foreground && foregroundRequested {
            stopWorker()
            transferVisiblePreview()
            NSApp.terminate(nil)
            return
        }
        if foreground || !enabled || !background || !allowedInBackground {
            if foreground { transferVisiblePreview() }
            stopWorker()
            if !foreground && (!allowedInBackground || !enabled || !background) && !handlingResponse && Date.now > idleExitAfter {
                NSApp.terminate(nil)
            }
            return
        }
        guard Date.now >= suspensionUntil, worker?.isRunning != true else { return }
        guard let executable = Bundle.main.executableURL else { return }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = ["--mail-worker"] + (MailAlertService.isolated ? ["--daymail-data-directory", MailAlertService.dataDirectory.path] : [])
        process.standardInput = pipe
        process.terminationHandler = { [weak self] terminated in
            let status = terminated.terminationStatus
            Task { @MainActor in
                guard let self, self.worker === terminated else { return }
                self.diagnostics.record(source: "Mail service", level: status == 0 ? "Info" : "Error",
                                        event: "Worker stopped", detail: "status=\(status)")
                self.worker = nil
                self.control = nil
                if status != 0 && terminated.terminationReason == .exit {
                    self.workerProblem = "Background mail could not start. Open Daymail and check Background Mail in Settings."
                    self.suspensionUntil = .now.addingTimeInterval(30)
                }
            }
        }
        do {
            try process.run()
            diagnostics.record(source: "Mail service", level: "Info", event: "Worker launched", detail: "")
            try? pipe.fileHandleForReading.close()
            worker = process
            control = pipe
        } catch {
            diagnostics.record(source: "Mail service", level: "Error", event: "Launch worker", detail: "code=\((error as NSError).code)")
            workerProblem = "Daymail could not start the background mail worker."
            suspensionUntil = .now.addingTimeInterval(30)
        }
    }

    private var foregroundRequested: Bool {
        // Never start checking if we cannot establish whether the app is opening.
        (try? AlertStoreLease.foregroundRequested(in: MailAlertService.dataDirectory)) ?? true
    }

    private func stopWorker() {
        // EOF also stops the child if this service is killed during an update or logout.
        try? control?.fileHandleForWriting.close()
        control = nil
    }

    fileprivate func respond(to command: AlertServiceCommand) async -> AlertServiceReply {
        do {
            switch command {
            case .status: break
            case .workerStatus(let message): workerProblem = message
            case .setBackgroundAllowed(let enabled):
                allowedInBackground = enabled
                MailAlertService.helperDefaults.set(enabled, forKey: Self.approvalKey)
                if !enabled { stopWorker() }
            case .yieldWorker:
                suspensionUntil = .now.addingTimeInterval(12)
                transferVisiblePreview()
                stopWorker()
                for _ in 0..<120 where worker?.isRunning == true {
                    try await Task.sleep(for: .milliseconds(40))
                }
                if worker?.isRunning == true {
                    throw AlertServiceError("Background mail is finishing a check. Try opening Daymail again.")
                }
            case .authorize:
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            case .preflight(let accounts):
                (accessProblem, blockedAccountIDs) = await BackgroundMailWorker.checkAccess(accounts)
            case .test:
                let content = UNMutableNotificationContent()
                content.title = "Daymail notifications are working"
                content.body = "New mail alerts will appear here."
                content.sound = .default
                content.userInfo = ["messageID": "daymail-test-notification", "accountID": "00000000-0000-0000-0000-000000000000",
                                    "scope": MailAlertService.notificationScope]
                try await submit(content, identifier: "daymail.test." + MailAlertService.notificationScope)
            case .send(let mail):
                guard MailAlertService.defaults.bool(forKey: MailAlertService.enabledKey) else {
                    throw AlertServiceError("Daymail notifications are off.")
                }
                guard !mail.id.isEmpty, UUID(uuidString: mail.accountID) != nil else {
                    throw AlertServiceError("The notification does not identify a message.")
                }
                let content = UNMutableNotificationContent()
                content.title = mail.sender
                content.body = mail.subject
                content.sound = .default
                content.userInfo = ["messageID": mail.id, "accountID": mail.accountID, "scope": MailAlertService.notificationScope]
                try await submitArrival(content, identifier: mail.id)
            case .loadPreview, .refreshPreview, .confirmPreviewLink:
                throw AlertServiceError("The preview must be loaded by the current mail worker.")
            }
            return await settings()
        } catch {
            diagnostics.record(source: "Mail service", level: "Error", event: "Notification request", detail: "code=\((error as NSError).code)")
            var reply = await settings()
            reply.error = error.localizedDescription
            return reply
        }
    }

    private func submit(_ content: UNMutableNotificationContent, identifier: String) async throws {
        let current = await center.notificationSettings()
        guard current.authorizationStatus == .authorized || current.authorizationStatus == .provisional else {
            throw AlertServiceError("Allow notifications for Daymail Mail Service in System Settings.")
        }
        try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    // The store's pending row survives a connection loss. If the system accepted its
    // request before that loss, acknowledge the retry without presenting it again.
    private func submitArrival(_ content: UNMutableNotificationContent, identifier: String) async throws {
        if let pending = sending[identifier] { return try await pending.value }
        let task = Task {
            let receiptKey = "recentlySubmittedArrivalIDs"
            let defaults = MailAlertService.helperDefaults
            if (defaults.stringArray(forKey: receiptKey) ?? []).contains(identifier) { return }
            let delivered = await center.deliveredNotifications()
            let pending = await center.pendingNotificationRequests()
            if !delivered.contains(where: { $0.request.identifier == identifier }) &&
                !pending.contains(where: { $0.identifier == identifier }) {
                try await submit(content, identifier: identifier)
            }
            var receipts = defaults.stringArray(forKey: receiptKey) ?? []
            receipts.append(identifier)
            defaults.set(Array(receipts.suffix(2048)), forKey: receiptKey)
        }
        sending[identifier] = task
        defer { sending[identifier] = nil }
        try await task.value
    }

    private func settings() async -> AlertServiceReply {
        let current = await center.notificationSettings()
        var result = AlertServiceReply()
        switch current.authorizationStatus {
        case .notDetermined: result.authorization = "notDetermined"
        case .denied: result.authorization = "denied"
        case .authorized: result.authorization = "authorized"
        case .provisional: result.authorization = "provisional"
        @unknown default: result.authorization = "unknown"
        }
        switch current.alertStyle {
        case .alert: result.alertStyle = "alert"
        case .banner: result.alertStyle = "banner"
        default: result.alertStyle = "none"
        }
        result.alertsEnabled = current.alertSetting == .enabled
        result.soundEnabled = current.soundSetting == .enabled
        result.workerProblem = accessProblem ?? workerProblem
        result.blockedAccountIDs = blockedAccountIDs
        return result
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completion: @escaping @Sendable () -> Void) {
        let info = response.notification.request.content.userInfo
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              (info["scope"] as? String ?? "personal") == MailAlertService.notificationScope,
              let id = info["messageID"] as? String, !id.isEmpty,
              let account = info["accountID"] as? String, UUID(uuidString: account) != nil else {
            completion()
            return
        }
        Task { @MainActor in
            handlingResponse = true
            defer { handlingResponse = false; completion() }
            let target = AlertPreviewTarget(id: id, accountID: account)
            let prefs = MailAlertService.defaults
            let background = prefs.object(forKey: MailAlertService.backgroundKey) as? Bool ?? true
            if !mainRunning && !foregroundRequested && allowedInBackground && background && prefs.bool(forKey: MailAlertService.enabledKey) {
                showWorkerPreview(target)
            } else {
                await routeToMain(target)
            }
        }
    }

    private func showWorkerPreview(_ target: AlertPreviewTarget) {
        workerPreview = target
        supervise()
        let source = MiniMailSource(load: { id, account in
            // A click can arrive in the interval between foreground exit and the
            // helper acquiring the store or starting its listener.
            for _ in 0..<120 {
                try Task.checkCancellation()
                if (try? await MailAlertService.request(.status, worker: true)) != nil { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            let reply = try await MailAlertService.request(
                .loadPreview(AlertPreviewTarget(id: id, accountID: account ?? target.accountID)), worker: true)
            guard let data = reply.previewData else { throw AlertServiceError("This message is unavailable.") }
            return try JSONDecoder().decode(MessageItem.self, from: data)
        }, refresh: { previous in
            var header = MessageItem()
            header.id = previous.id
            header.accountID = previous.accountID
            header.riskBand = previous.riskBand
            header.risk = previous.risk
            header.requiresReview = previous.requiresReview
            header.analysisSource = previous.analysisSource
            let reply = try await MailAlertService.request(.refreshPreview(try JSONEncoder().encode(header)), worker: true)
            guard let data = reply.previewData else { return nil }
            let current = try JSONDecoder().decode(MessageItem.self, from: data)
            var updated = previous
            updated.riskBand = current.riskBand
            updated.risk = current.risk
            updated.requiresReview = current.requiresReview
            updated.analysisSource = current.analysisSource
            return updated
        }, confirmLink: { id, account in
            let reply = try await MailAlertService.request(.confirmPreviewLink(AlertPreviewTarget(id: id, accountID: account)), worker: true)
            return reply.confirmLink ?? true
        })
        MiniMailPanel.shared.show(id: target.id, accountID: target.accountID, source: source,
            composeInDaymail: { [weak self] draft in
                self?.workerPreview = nil
                Task { await self?.composeInMain(draft, source: target) }
            }, seeInDaymail: { [weak self] id in
                self?.workerPreview = nil
                let full = AlertPreviewTarget(id: id, accountID: target.accountID, openFull: true)
                Task { await self?.routeToMain(full) }
            })
    }

    private func transferVisiblePreview() {
        guard let target = workerPreview else { return }
        workerPreview = nil
        guard MiniMailPanel.shared.isVisible else { return }
        // Commit the route synchronously before a retiring service exits.
        do { try publishPreview(target) }
        catch { workerProblem = "Daymail could not open the message. Reopen Daymail to see the alert."; return }
        MiniMailPanel.shared.dismiss()
    }

    private func composeInMain(_ draft: ComposeDraft, source: AlertPreviewTarget) async {
        var link = URLComponents()
        link.scheme = "mailto"
        link.queryItems = [("to", draft.to), ("cc", draft.cc), ("bcc", draft.bcc), ("subject", draft.subject), ("body", draft.body)]
            .filter { !$0.1.isEmpty }.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = link.url else { return }
        await routeToMain(AlertPreviewTarget(id: source.id, accountID: source.accountID, openFull: true, composeURL: url))
    }

    private func publishPreview(_ target: AlertPreviewTarget) throws {
        try MailAlertService.recordPreview(target)
        DistributedNotificationCenter.default().postNotificationName(MailAlertService.previewChanged, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private func routeToMain(_ target: AlertPreviewTarget) async {
        do {
            try publishPreview(target)
            if !mainRunning && !foregroundRequested {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = target.openFull
                config.createsNewApplicationInstance = MailAlertService.isolated
                config.arguments = ["--daymail-alert-preview"] + (MailAlertService.isolated ? ["--daymail-data-directory", MailAlertService.dataDirectory.path] : [])
                var environment = ["DAYMAIL_ALERT_LAUNCH": "1"]
                if MailAlertService.isolated { environment["DAYMAIL_DATA_DIRECTORY"] = MailAlertService.dataDirectory.path }
                config.environment = environment
                _ = try await NSWorkspace.shared.openApplication(at: MailAlertService.containingApplication, configuration: config)
            }
        } catch { workerProblem = "Daymail could not open the message. Reopen Daymail to see the alert." }
    }
}
