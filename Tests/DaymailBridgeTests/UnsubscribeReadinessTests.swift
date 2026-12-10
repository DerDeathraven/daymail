import Foundation
import Testing
@testable import DaymailBridge

private struct BrowserCheckFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    func install(nodeScript: String) throws {
        let driver = directory.appendingPathComponent("playwright/driver")
        try FileManager.default.createDirectory(at: driver.appendingPathComponent("package"), withIntermediateDirectories: true)
        for path in ["worker.mjs", "public-proxy.mjs", "playwright/driver/package/index.mjs"] {
            try Data().write(to: directory.appendingPathComponent(path))
        }
        let node = driver.appendingPathComponent("node")
        try Data(("#!/bin/sh\n" + nodeScript).utf8).write(to: node)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@Test func unsubscribeReadinessDiagnosesIncompleteInstallation() async {
    let readiness = await DaymailUnsubscribeBrowser(resources: nil).checkReadiness()
    #expect(readiness == .helperMissing)
    #expect(readiness.repairPrompt?.contains("Playwright") == true)
}

@Test(arguments: [
    ("ready", UnsubscribeBrowserReadiness.ready), ("browserMissing", .browserMissing),
    ("launchFailed", .launchFailed), ("unknown", .helperMissing)
])
func unsubscribeReadinessUsesOnlyAnOperationAndOffersTheMatchingRepair(
    status: String, expected: UnsubscribeBrowserReadiness
) async throws {
    let fixture = BrowserCheckFixture()
    defer { fixture.remove() }
    // Fail if the check ever starts passing a URL, recipient, or agent path to the helper.
    try fixture.install(nodeScript: """
        input=$(/bin/cat)
        [ "$input" = '{"operation":"checkBrowser"}' ] || exit 2
        echo '{"status":"\(status)"}'
        """)
    let readiness = await DaymailUnsubscribeBrowser(resources: fixture.directory).checkReadiness()
    #expect(readiness == expected)
    #expect((readiness.repairPrompt == nil) == readiness.isReady)
    if readiness == .browserMissing { #expect(readiness.repairPrompt?.contains("/Applications") == true) }
}

@Test func unsubscribeReadinessTimesOutAHungHelper() async throws {
    let fixture = BrowserCheckFixture()
    defer { fixture.remove() }
    try fixture.install(nodeScript: "exec /bin/sleep 30")
    let browser = DaymailUnsubscribeBrowser(resources: fixture.directory, probeTimeout: 0.1)
    let start = ContinuousClock.now
    #expect(await browser.checkReadiness() == .launchFailed)
    #expect(start.duration(to: .now) < .seconds(5))
}
