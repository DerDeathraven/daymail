import XCTest

@MainActor
final class DaymailUITests: XCTestCase {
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
            let start = app.buttons["onboarding.addAccount"]
            XCTAssertTrue(start.waitForExistence(timeout: 20))
            XCTAssertTrue(app.buttons["onboarding.appleMail"].exists)
            start.click()
            let editor = app.sheets.firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 4))
            let save = editor.buttons["Save Account"]
            XCTAssertFalse(save.isEnabled)
            editor.buttons["Cancel"].click()
            XCTAssertTrue(start.waitForExistence(timeout: 4))
        }
    }

    func testOpenAssistanceAndPreferencesFromEmptyMailbox() throws {
        try isolatedApp { app in
            XCTAssertTrue(app.buttons["onboarding.addAccount"].waitForExistence(timeout: 20))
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
}
