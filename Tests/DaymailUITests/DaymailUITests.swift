import AppKit
import XCTest

@MainActor
final class DaymailUITests: XCTestCase {
    func testColdNotificationClickPreviewsBeforeOpeningDaymail() throws {
        continueAfterFailure = false
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DaymailPreview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: directory)
        }
        let target = ["id": "daymail-test-notification", "accountID": "", "receipt": UUID().uuidString]
        let routes = directory.appendingPathComponent(".notification-routes")
        try FileManager.default.createDirectory(at: routes, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(target).write(to: routes.appendingPathComponent("pending.json"))
        app.launchArguments = ["--daymail-alert-preview", "--daymail-data-directory", directory.path]
        let bundleID = "local.daymail.client"
        let priorPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        app.launch()

        let panel = app.dialogs["notification.preview"]
        let handoff = panel.buttons["notification.seeInDaymail"]
        XCTAssertTrue(panel.staticTexts.matching(NSPredicate(format: "value == %@", "Test notification")).firstMatch
            .waitForExistence(timeout: 20))
        XCTAssertTrue(panel.staticTexts.matching(NSPredicate(format: "value == %@", "Looks safe")).firstMatch.exists)
        XCTAssertTrue(handoff.isEnabled)
        // XCTest also exposes hidden AppKit windows. Verify the visible surfaces of this exact launch.
        let newApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { !priorPIDs.contains($0.processIdentifier) }
        XCTAssertEqual(newApps.count, 1)
        let fixturePID = try XCTUnwrap(newApps.first).processIdentifier
        let windows = try XCTUnwrap(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                             kCGNullWindowID) as? [[String: Any]])
        let layers = windows.compactMap { window -> Int? in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == fixturePID,
                  ((window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: NSNumber],
                  (bounds["Width"]?.doubleValue ?? 0) > 200, (bounds["Height"]?.doubleValue ?? 0) > 150 else { return nil }
            return (window[kCGWindowLayer as String] as? NSNumber)?.intValue
        }
        XCTAssertTrue(layers.contains(NSWindow.Level.floating.rawValue), "Visible test-app layers: \(layers)")
        XCTAssertFalse(layers.contains(NSWindow.Level.normal.rawValue), "Visible test-app layers: \(layers)")
        XCTAssertFalse(app.buttons["conversation.compactMap"].exists)
        handoff.click()

        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
        let exactMessage = app.staticTexts["notification.fullSubject"]
        XCTAssertTrue(exactMessage.waitForExistence(timeout: 15))
        XCTAssertTrue(exactMessage.label == "Test notification" || exactMessage.value as? String == "Test notification")
        XCTAssertTrue(app.buttons["welcome.skip"].waitForNonExistence(timeout: 3))
    }

    private func isolatedApp(_ verify: (XCUIApplication) throws -> Void) throws {
        continueAfterFailure = false
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DaymailUITests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let app = XCUIApplication()
        app.launchEnvironment["DAYMAIL_DATA_DIRECTORY"] = directory.path
        app.launch()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: directory)
        }
        try verify(app)
    }

    func testAccountOnboardingRequiresConnectionDetailsAndCancelsCleanly() throws {
        try isolatedApp { app in
            let start = app.buttons["welcome.imap"]
            XCTAssertTrue(start.waitForExistence(timeout: 20))
            XCTAssertTrue(app.buttons["welcome.appleMail"].exists)
            let welcome = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            welcome.name = "Daymail on first launch"
            welcome.lifetime = .keepAlways
            add(welcome)
            start.click()
            let save = app.buttons["Save Account"].firstMatch
            XCTAssertTrue(save.waitForExistence(timeout: 4))
            XCTAssertFalse(save.isEnabled)
            app.buttons["Cancel"].firstMatch.click()
            XCTAssertTrue(save.waitForNonExistence(timeout: 4))
            XCTAssertTrue(start.waitForExistence(timeout: 4))
        }
    }

    func testOpenAssistanceAndPreferencesFromEmptyMailbox() throws {
        try isolatedApp { app in
            let later = app.buttons["welcome.skip"]
            XCTAssertTrue(later.waitForExistence(timeout: 20))
            later.click()
            XCTAssertTrue(later.waitForNonExistence(timeout: 4))
            app.terminate()
            app.launch()
            XCTAssertTrue(app.buttons["onboarding.addAccount"].waitForExistence(timeout: 20))
            XCTAssertFalse(later.exists)
            app.menuBars.menuBarItems["Mailbox"].click()
            app.menuItems["Filing Rules…"].click()
            XCTAssertTrue(app.staticTexts["No filing suggestions"].waitForExistence(timeout: 5))
            if !app.staticTexts["Ask Mail"].firstMatch.exists {
                app.buttons["Tools"].firstMatch.click()
            }
            app.staticTexts["Ask Mail"].firstMatch.click()
            XCTAssertTrue(app.staticTexts["Ask about your mail"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Ask"].firstMatch.isEnabled)
            app.typeKey(",", modifierFlags: .command)
            let intelligence = app.buttons["Intelligence"].firstMatch
            XCTAssertTrue(intelligence.waitForExistence(timeout: 5))
            intelligence.click()
            XCTAssertTrue(app.buttons["Download Local Model"].waitForExistence(timeout: 5))
            app.buttons["Privacy"].firstMatch.click()
            XCTAssertTrue(app.staticTexts["No recorded requests"].waitForExistence(timeout: 5))
        }
    }

    func testWelcomeChecksCanBeFinishedAndReopenedFromEmptyMailbox() throws {
        try isolatedApp { app in
            let next = app.buttons["welcome.checks"]
            XCTAssertTrue(next.waitForExistence(timeout: 20))
            next.click()
            XCTAssertTrue(app.staticTexts["Check your setup"].waitForExistence(timeout: 4))
            let retry = app.buttons["welcome.retry"]
            XCTAssertTrue(retry.exists)
            let done = app.buttons["welcome.done"]
            done.click()
            XCTAssertTrue(done.waitForNonExistence(timeout: 4))
            app.terminate()
            app.launch()
            XCTAssertTrue(app.buttons["onboarding.addAccount"].waitForExistence(timeout: 20))
            XCTAssertFalse(next.exists)
            app.buttons["onboarding.welcome"].click()
            XCTAssertTrue(next.waitForExistence(timeout: 4))
            app.buttons["welcome.skip"].click()
            XCTAssertTrue(next.waitForNonExistence(timeout: 4))
        }
    }
}

extension DaymailUITests {
    /// This opt-in check uses the packaged sender's signed identity and the same
    /// status and test handlers as Settings, independently of any open mail window.
    func testInstalledNotificationStatusAndApprovedDelivery() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let appPath = environment["DAYMAIL_NOTIFICATION_DIAGNOSTIC_APP"],
              let reportPath = environment["DAYMAIL_NOTIFICATION_DIAGNOSTIC_RESULT"] else {
            throw XCTSkip("Set an explicit installed app path and diagnostic report location for this live check.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DaymailPermission-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let helper = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Library/LoginItems/DaymailMailService.app")
        let instance = Process()
        instance.executableURL = try XCTUnwrap(Bundle(url: helper)?.executableURL)
        instance.arguments = ["--notification-status", "--daymail-data-directory", directory.path]
        let allowTest = environment["DAYMAIL_NOTIFICATION_DIAGNOSTIC_SEND"] == "1"
        if allowTest { instance.arguments?.append("--test-notification-if-authorized") }
        let sessionKeys = ["HOME", "USER", "LOGNAME", "TMPDIR", "PATH", "LANG", "LC_CTYPE", "__CF_USER_TEXT_ENCODING"]
        instance.environment = environment.filter { sessionKeys.contains($0.key) }
        let output = Pipe()
        instance.standardOutput = output
        instance.standardError = FileHandle.nullDevice
        try instance.run()
        defer { if instance.isRunning { instance.terminate() } }
        for _ in 0..<200 where instance.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        guard !instance.isRunning else { return XCTFail("The packaged notification status query timed out.") }
        let bytes = try XCTUnwrap(try output.fileHandleForReading.readToEnd())
        let result = try JSONDecoder().decode(PackagedNotificationStatus.self, from: bytes)
        try bytes.write(to: URL(fileURLWithPath: reportPath), options: .atomic)
        XCTAssertEqual(instance.terminationStatus, 0)
        XCTAssertTrue(["notDetermined", "denied", "authorized", "provisional"].contains(result.authorization))
        XCTAssertEqual(result.testSent, allowTest && result.authorization == "authorized" && result.alertsEnabled && result.alertStyle != "none")
        if result.testSent { XCTAssertTrue(result.testDelivered, "The synthetic notification was submitted but was not found in Notification Center.") }
    }
}

private struct PackagedNotificationStatus: Decodable {
    let authorization, alertStyle: String
    let alertsEnabled, testSent, testDelivered: Bool
}
