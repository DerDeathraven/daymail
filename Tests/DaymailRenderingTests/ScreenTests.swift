import AppKit
import CryptoKit
import ScreenCaptureKit
@testable import DaymailAlertSupport
@testable import DaymailBridge
@testable import MailIntelligence
import MailStore
@testable import MailTransportKit
import SwiftUI
import Synchronization
import WebKit
import XCTest

private extension View {
    func withFixtureContacts() -> some View {
        environment(\.phonebookLookup, { address, _ in
            guard address == "maya@agency.example" else { return .noMatch }
            return .match(PhonebookContact(name: "Maya Chen", jobTitle: "Recruiter", organization: "Example Agency"))
        })
    }
}

private actor SyntheticProfileProvider: LocalInference, CloudAnalysis, CodexAnalysis {
    private(set) var requests = 0
    func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
        #"{"voice":"Warm and clear.","formality":"Casual.","structure":"Short sentences.","openings":"Greet briefly.","language":"Match the thread.","reply1":"Tuesday works.","reply2":"Can you send the file?","reply3":"Thanks! More tomorrow."}"#
    }

    func respond(to request: SanitizedAnalysisRequest, key: String) async throws -> CloudReply {
        XCTFail("Local wizard contacted the API")
        throw IntelligenceError.unsafe
    }

    func respond(to request: SanitizedCodexRequest, beforeDispatch: @Sendable () async throws -> Void) async throws -> String {
        try await beforeDispatch()
        requests += 1
        let body = String(decoding: request.stdin, as: UTF8.self)
        XCTAssertTrue(body.contains("sizeLimits") && body.contains("fileUploads"))
        XCTAssertFalse(body.contains("example.org") || body.contains("private-marker") || body.contains("Edited guide"))
        return #"{"purpose":"Product support.","themes":"Upload limits.","requests":"Larger files.","signals":"Blocked uploads."}"#
    }
}

private struct SyntheticReplyProvider: LocalInference, CodexAnalysis {
    func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
        #"{"message1":"Please review the invoice tomorrow."}"#
    }

    func respond(to request: SanitizedCodexRequest, beforeDispatch: @Sendable () async throws -> Void) async throws -> String {
        try await beforeDispatch()
        return #"{"text":"I can review the invoice tomorrow.","references":[1],"uncertain":false}"#
    }
}

private struct WelcomeBrowserFixture: UnsubscribeBrowsing {
    let result: UnsubscribeBrowserReadiness
    func checkReadiness() async -> UnsubscribeBrowserReadiness { result }
    func unsubscribe(url: URL, recipient: String, allowCodex: Bool) async -> UnsubscribeBrowserResult {
        XCTFail("Setup checks must never request an unsubscribe")
        return .failed("Unexpected publisher contact")
    }
}

@MainActor
final class ScreenTests: XCTestCase {
    private func twoInboxWorkspace(in directory: URL, pasteboard: NSPasteboard = .general) async throws -> (MailClient, Desk) {
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.codexStatus = { .unavailable }
        client.environment.makeAppleMailTransport = { id, address in
            AppleMailTransport(accountID: id, address: address) { request in
                switch request.op {
                case "inventory":
                    return id == "Personal" ? Data(#"{"ok":true,"value":[1,2]}"#.utf8)
                                            : Data(#"{"ok":true,"value":[1]}"#.utf8)
                case "setFlags":
                    let uid = try XCTUnwrap(request.uid)
                    XCTAssertEqual(request.expected?.messageID, "\(id)-\(uid)@example.org")
                    XCTAssertEqual(request.folder, "INBOX")
                    XCTAssertNotNil(request.read)
                    XCTAssertNil(request.flagged)
                    return Data(#"{"ok":true,"value":true}"#.utf8)
                default: throw AppleMailAutomationError.unsupported
                }
            }
        }
        try await client.perform(.start)
        for (index, name) in ["Personal", "Studio"].enumerated() {
            var settings = AccountSettings()
            settings.name = name
            settings.address = name.lowercased() + "@example.org"
            settings.appleMailAccountID = name
            try await client.storeAccount(settings)
            let account = try XCTUnwrap(UUID(uuidString: settings.id))
            let validity = try await client.transport(settings.id).inventory(folder: "INBOX").uidValidity
            let messages = index == 0 ? [("Saturday walk", "Alex Rivera", "Shall we meet at the west entrance?"),
                                         ("Library reminder", "City Library", "Your reservation is ready to collect.")]
                                      : [("December proof", "Iris Vale", "The revised cover is ready for review.")]
            for (offset, item) in messages.enumerated() {
                let uid = UInt32(offset + 1)
                let stamp = Calendar.current.startOfDay(for: .now).addingTimeInterval(Double(36_000 - index * 600 - offset * 1200))
                _ = try await client.cache(RemoteMessage(uid: uid, subject: item.0,
                    sender: item.1 + " <hello@example.org>", date: stamp, messageID: "<\(name)-\(uid)@example.org>", text: item.2),
                    in: MailLocation(account, "INBOX", validity, uid), body: true, historical: true)
            }
        }
        let desk = Desk(client: client, pasteboard: pasteboard)
        desk.starting = false
        desk.location = .mail(.inbox)
        await desk.refreshList()
        XCTAssertEqual(client.state.messages.count, 3)
        return (client, desk)
    }

    func testMailboxMenuCopiesRightClickedEmailAsAIContext() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let (client, desk) = try await twoInboxWorkspace(in: directory, pasteboard: pasteboard)
        // AppKit releases the menu and hosting view asynchronously. Wait for their database handles.
        addTeardownBlock { [weak client] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while client != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            if client == nil { try FileManager.default.removeItem(at: directory) }
        }
        let host = NSHostingController(rootView: Workspace().environmentObject(client).environmentObject(desk).withFixtureContacts())
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer {
            window.contentViewController = nil
            window.close()
        }
        window.setContentSize(NSSize(width: 1200, height: 720))
        window.makeKeyAndOrderFront(nil)
        func table() -> NSTableView? {
            host.view.layoutSubtreeIfNeeded()
            return descendant(NSTableView.self, in: host.view) { $0.numberOfRows == 4 && $0.bounds.width > 240 }
        }
        try await waitForReader("the inbox messages") { table() != nil }
        let list = try XCTUnwrap(table())
        list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try await waitForReader("the open email") { client.state.selected?.subject == "Saturday walk" }
        let row = list.rect(ofRow: 2)
        let location = list.convert(NSPoint(x: row.midX, y: row.midY), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: location,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(list.menu(for: event))
        menu.update()
        let item = try XCTUnwrap(menu.item(withTitle: "Copy as AI Context"))
        menu.performActionForItem(at: menu.index(of: item))
        try await waitForReader("the clipboard confirmation") { desk.contextCopyStatus == .copied }
        XCTAssertNil(desk.failure)
        let markdown = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(markdown.hasPrefix("# Email context"))
        XCTAssertTrue(markdown.contains("Iris Vale <hello@example.org>"))
        XCTAssertTrue(markdown.contains("The revised cover is ready for review."))
        XCTAssertFalse(markdown.contains("Saturday walk"))
        XCTAssertEqual(client.state.selected?.subject, "Saturday walk")
    }

    func testCopyAIContextPreservesClipboardOnLoadFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let (client, desk) = try await twoInboxWorkspace(in: directory, pasteboard: pasteboard)
        var missing = try XCTUnwrap(client.state.messages.first)
        missing.id = UUID().uuidString
        pasteboard.setString("Previous clipboard text", forType: .string)
        let changeCount = pasteboard.changeCount
        await desk.copyAIContext(for: missing)
        XCTAssertNotNil(desk.failure)
        XCTAssertNil(desk.contextCopyStatus)
        XCTAssertEqual(pasteboard.changeCount, changeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), "Previous clipboard text")
    }

    func testTwoInboxesAtMinimumAndDefaultWindowSizes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, desk) = try await twoInboxWorkspace(in: directory)
        for (width, height) in [(950, 590), (1240, 790)] {
            for dark in [false, true] {
                let workspace = Workspace().environmentObject(client).environmentObject(desk)
                    .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light)
                try await render(workspace, width: CGFloat(width), height: CGFloat(height),
                    name: "Inboxes \(width) " + (dark ? "dark" : "light"), appearance: dark ? .darkAqua : .aqua,
                    captureWindow: true, ready: { client.state.messages.count == 3 })
            }
        }
    }

    func testAccountUnreadBadgeAndInboxNameReplacePriorFilters() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, desk) = try await twoInboxWorkspace(in: directory)
        let personal = try XCTUnwrap(client.state.accounts.first { $0.settings.name == "Personal" })
        let scope = MailScope.accountInbox(accountID: personal.id)
        let controller = NSHostingController(rootView: Workspace().environmentObject(client).environmentObject(desk).withFixtureContacts())
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 950, height: 590))
        window.makeKeyAndOrderFront(nil)
        // Section header, All Inboxes, then the first account. Exercise its two independent actions.
        func accountRow() -> (table: NSTableView, rect: NSRect)? {
            controller.view.layoutSubtreeIfNeeded()
            guard let table = descendant(NSTableView.self, in: controller.view, matching: {
                $0.bounds.width < 260 && $0.numberOfRows >= 5
            }), table.numberOfRows > 2 else { return nil }
            return (table, table.rect(ofRow: 2))
        }
        desk.search = "old query"
        desk.activeRisk = .scam
        try await waitForReader("the prefiltered inbox and account rows") {
            accountRow() != nil && client.scope == .inbox && client.query == "old query" && client.state.messages.isEmpty
        }
        let row = try XCTUnwrap(accountRow())
        let badge = NSPoint(x: row.rect.maxX - 26, y: row.rect.midY)
        try click(at: row.table.convert(badge, to: nil), in: window)
        XCTAssertEqual(desk.location, .mail(scope))
        XCTAssertTrue(desk.unreadToday)
        try await waitForReader("the two unread messages in Personal") {
            desk.location == .mail(scope) && desk.unreadToday && client.state.messages.count == 2
        }
        XCTAssertTrue(client.state.messages.allSatisfy { $0.accountID == personal.id && !$0.isRead })
        XCTAssertEqual(client.state.unreadTodayByAccount[personal.id], 2)
        XCTAssertEqual(client.query, "")
        XCTAssertNil(client.listRisk)
        let message = try XCTUnwrap(client.state.messages.first)
        try await client.perform(.read(message.id, true))
        XCTAssertEqual(client.state.messages.count, 1)
        XCTAssertEqual(client.state.unreadTodayByAccount[personal.id], 1)
        let name = NSPoint(x: row.rect.midX, y: row.rect.midY)
        try click(at: row.table.convert(name, to: nil), in: window)
        try await waitForReader("the full Personal inbox") { !desk.unreadToday && client.state.messages.count == 2 }
    }

    func testOpeningUnreadMailKeepsTheMessageInTheReader() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, desk) = try await twoInboxWorkspace(in: directory)
        let personal = try XCTUnwrap(client.state.accounts.first { $0.settings.name == "Personal" })
        desk.openInbox(.accountInbox(accountID: personal.id), unreadOnly: true)
        await desk.refreshList()
        let message = try XCTUnwrap(client.state.messages.first)
        let controller = NSHostingController(rootView: Workspace().environmentObject(client).environmentObject(desk).withFixtureContacts())
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 1200, height: 720))
        window.makeKeyAndOrderFront(nil)
        func inboxTable() -> NSTableView? {
            controller.view.layoutSubtreeIfNeeded()
            return descendant(NSTableView.self, in: controller.view) { $0.bounds.width > 260 && $0.numberOfRows == 3 }
        }
        try await waitForReader("two unread messages") { inboxTable() != nil }
        let list = try XCTUnwrap(inboxTable())
        list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try await waitForReader("the opened message to leave Unread today") {
            controller.view.layoutSubtreeIfNeeded()
            return client.state.selected?.id == message.id && client.state.selected?.isRead == true &&
                client.state.messages.count == 1 && list.numberOfRows == 2
        }
        try await waitForReader("the opened message to stay visible in the reader") {
            controller.view.layoutSubtreeIfNeeded()
            return self.descendant(NSScrollView.self, in: controller.view) {
                $0.bounds.width > 300 && $0.convert($0.bounds, to: controller.view).midX > controller.view.bounds.width * 0.6
            } != nil
        }
        XCTAssertEqual(client.state.selected?.body, "Shall we meet at the west entrance?")
        XCTAssertEqual(client.state.messages.first?.subject, "Library reminder")
        XCTAssertEqual(client.state.unreadTodayByAccount[personal.id], 1)
        try await client.perform(.read(message.id, false))
        try await waitForReader("the manually unread message to return to the list") {
            list.numberOfRows == 3 && client.state.unreadTodayByAccount[personal.id] == 2
        }
        XCTAssertEqual(client.state.selected?.isRead, false)
    }

    func testFilingReviewShowsGroupedExamplesAndSavedRules() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.codexStatus = { .unavailable }
        try await client.perform(.start)
        var account = AccountSettings()
        account.name = "Studio"
        account.address = "studio@example.org"
        try await client.storeAccount(account)
        client.accounts[account.id]?.folders = ["INBOX", "Receipts"]
        client.refreshState()
        let uuid = try XCTUnwrap(UUID(uuidString: account.id))
        let category = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":false,"category":"Receipts","explanation":"Print receipt.","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
        for uid: UInt32 in [1, 2] {
            let id = try await client.cache(RemoteMessage(uid: uid, subject: "Print receipt", sender: "Press <orders@example.org>",
                date: .now, text: "Thank you for your order."), in: MailLocation(uuid, "INBOX", 1, uid), body: true, historical: true)
            try await client.repository.analyze(id, result: category, attention: false, review: false, riskBand: .safe)
        }
        let desk = Desk(client: client)
        desk.starting = false
        desk.showFilingSuggestions(account: account.id)
        let view = RulesView().environmentObject(client).environmentObject(desk).background(.background)
        try await renderInBothAppearances(view, width: 720, height: 480, name: "Filing suggestions")
        let suggestions = try await client.filingSuggestions(account: account.id)
        let proposal = try XCTUnwrap(suggestions.first)
        XCTAssertEqual(proposal.count, 2)
        let rule = proposal.draft(availableFolders: client.filingFolders(for: account.id))
        try await render(RuleEditor(rule: rule, reviewingSuggestion: true).environmentObject(client),
                         width: 490, height: 480, name: "Review suggested rule")
        try await client.perform(.saveRule(rule))
        desk.rulesTab = .saved
        try await render(view, width: 720, height: 480, name: "Saved filing rules")
    }

    func testMailboxShowsLoadingAndCancelsTheFetchWhenSelectingCachedMail() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.codexStatus = { .unavailable }
        client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
        let fetch = Mutex((started: false, cancelled: false))
        let writes = Mutex<[Bool]>([])
        let transport = AppleMailTransport(accountID: "test", address: "owner@example.invalid") { request in
            if request.op == "inventory" { return Data(#"{"ok":true,"value":[1,2]}"#.utf8) }
            if request.op == "setFlags" {
                XCTAssertEqual(request.uid, 2)
                XCTAssertNil(request.flagged)
                let read = try XCTUnwrap(request.read)
                writes.withLock { $0.append(read) }
                return Data(#"{"ok":true,"value":true}"#.utf8)
            }
            guard request.op == "fetch" else { throw MailTransportError.missingMessage }
            fetch.withLock { $0.started = true }
            do { try await Task.sleep(for: .seconds(30)) }
            catch { fetch.withLock { $0.cancelled = Task.isCancelled }; throw error }
            throw MailTransportError.missingMessage
        }
        client.environment.makeAppleMailTransport = { _, _ in transport }
        try await client.perform(.start)
        var account = AccountSettings()
        account.appleMailAccountID = "test"
        try await client.storeAccount(account)
        let accountID = try XCTUnwrap(UUID(uuidString: account.id))
        let validity = try await transport.inventory(folder: "INBOX").uidValidity
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await client.cache(RemoteMessage(uid: 1, subject: "First subject", sender: "maya@example.invalid",
            date: day, messageID: "<first@example.invalid>", text: "Indexed preview"),
            in: MailLocation(accountID, "INBOX", validity, 1), body: false, historical: true)
        let cached = try await client.cache(RemoteMessage(uid: 2, subject: "Second subject", sender: "lee@example.invalid",
            date: day.addingTimeInterval(-60), messageID: "<second@example.invalid>", text: "Cached second message"),
            in: MailLocation(accountID, "INBOX", validity, 2), body: true, historical: true)
        let desk = Desk(client: client)
        desk.starting = false
        desk.location = .mail(.inbox)
        let host = NSHostingView(rootView: Workspace().environmentObject(client).environmentObject(desk).withFixtureContacts())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        func table() -> NSTableView? {
            descendant(NSTableView.self, in: host) { $0.numberOfRows == 3 && $0.bounds.width > 240 }
        }
        try await waitForReader("the two mailbox rows") { table() != nil }
        let list = try XCTUnwrap(table())
        list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try await waitForReader("the pending message's progress indicator") {
            fetch.withLock { $0.started } && descendant(NSProgressIndicator.self, in: host) != nil
        }
        XCTAssertNil(client.state.selected)
        XCTAssertTrue(fetch.withLock { $0.started })
        XCTAssertEqual(list.selectedRow, 1)
        list.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        try await waitForReader("the cached message to be marked read and the earlier fetch to be cancelled") {
            client.state.selected?.id == cached && client.state.selected?.isRead == true &&
                fetch.withLock { $0.cancelled } && writes.withLock { $0 == [true] }
        }
        XCTAssertEqual(client.state.selected?.body, "Cached second message")
        XCTAssertEqual(client.state.messages.map(\.isRead), [false, true])
        try await client.perform(.read(cached, false))
        await desk.refreshList()
        XCTAssertEqual(client.state.selected?.isRead, false)
        XCTAssertEqual(client.state.messages.map(\.isRead), [false, false])
        XCTAssertEqual(writes.withLock { $0 }, [true, false])
        XCTAssertNil(desk.failure)
    }

    func testReaderSidebarPrioritizesOnlyTheDisplayedThreadAndShowsProgress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        try await client.perform(.start)
        let account = AccountSettings()
        try await client.storeAccount(account)
        let accountID = try XCTUnwrap(UUID(uuidString: account.id))
        let id = try await client.cache(RemoteMessage(uid: 1, subject: "Interview", sender: "maya@example.net",
            date: .now, messageID: "<toolbar@example.net>", text: "Can you meet on Friday?"),
            in: MailLocation(accountID, "INBOX", 1, 1), body: true, historical: true)
        let replyID = try await client.cache(RemoteMessage(uid: 2, subject: "Re: Interview", sender: "jordan@example.org",
            date: .now.addingTimeInterval(60), messageID: "<reply@example.net>", references: ["<toolbar@example.net>"],
            text: "Friday morning works."), in: MailLocation(accountID, "Sent", 1, 2), body: true, historical: true)
        _ = try await client.cache(RemoteMessage(uid: 3, subject: "Other thread", sender: "lee@example.org",
            date: .now.addingTimeInterval(120), messageID: "<other@example.net>", text: "Here is the agenda."),
            in: MailLocation(accountID, "INBOX", 1, 3), body: true, historical: false)
        let desk = Desk(client: client)
        desk.starting = false
        desk.location = .citedMessage(id)
        let controller = NSHostingController(rootView: Workspace().environmentObject(client).environmentObject(desk).withFixtureContacts())
        controller.sceneBridgingOptions = [.toolbars]
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 1200, height: 720))
        window.makeKeyAndOrderFront(nil)

        let host = controller.view
        func inspector() -> NSScrollView? {
            descendant(NSScrollView.self, in: host) {
                (220...300).contains($0.bounds.width) && $0.convert($0.bounds, to: host).midX > host.bounds.width * 0.75
            }
        }
        try await waitForReader("the summary queue in the right-hand reader") {
            client.state.threadSummaryProgress?.total == 2 && inspector() != nil
        }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let sidebar = try XCTUnwrap(inspector())
        let visible = sidebar.contentView
        let top = visible.isFlipped ? visible.bounds.minY + 26 : visible.bounds.maxY - 26
        let icon = NSPoint(x: visible.bounds.maxX - 26, y: top)
        XCTAssertFalse(window.toolbar?.items.contains { $0.label == "Prioritize thread summaries" } ?? false)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let screenshot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        screenshot.name = "Summary icon in workspace"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        try click(at: visible.convert(icon, to: nil), in: window)
        try await waitForReader("the selected thread’s priority to persist") {
            client.state.threadSummaryProgress?.prioritized == true
        }
        for expected in [replyID, id] {
            let work = try await client.repository.nextPromotedMailSummary(now: .now, cachedOnly: true)
            guard case .message(let job) = work else { return XCTFail("Expected a pending per-email summary") }
            XCTAssertEqual(job.message.id, expected)
            _ = try await client.repository.finishMailSummary(.message(job), summary: "Discussed Friday’s interview.")
        }
        let extra = try await client.repository.nextPromotedMailSummary(now: .now, cachedOnly: true)
        XCTAssertNil(extra)
        await client.refreshThreadSummaryProgress()
        let finished = try XCTUnwrap(client.state.threadSummaryProgress)
        XCTAssertEqual(finished.readerStatus, "2 of 2 ready")
        XCTAssertFalse(finished.canMoveForward)
        XCTAssertFalse(finished.showsSpinner)
    }

    func testReaderShowsQueuePositionAndSpinsForPrioritizedOrRunningSummaries() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        var message = MessageItem()
        message.conversationID = "synthetic-interview"
        message.subject = "Interview availability"
        message.sender = "Maya Chen <maya@agency.example>"
        message.body = "Would Friday morning work for a call?"
        message.folder = "INBOX"
        client.state.selected = message
        client.state.modelInstalled = true

        func progress(_ phase: ThreadSummaryProgress.Phase, promoted: Int = 1) -> ThreadSummaryProgress {
            ThreadSummaryProgress(conversationID: message.conversationID, completed: 0, total: 1, promoted: promoted, phase: phase)
        }
        let routine = progress(.queued(ahead: nil), promoted: 0)
        XCTAssertTrue(routine.canMoveForward)
        XCTAssertFalse(routine.showsSpinner)
        let queued = progress(.queued(ahead: 3))
        XCTAssertEqual(queued.readerStatus, "0 of 1 ready · 3 ahead")
        XCTAssertTrue(queued.showsSpinner)
        XCTAssertTrue(queued.canMoveForward)
        let next = progress(.queued(ahead: 0))
        XCTAssertEqual(next.readerStatus, "0 of 1 ready · Up next")
        XCTAssertFalse(next.canMoveForward)
        XCTAssertTrue(next.showsSpinner)
        for phase in [ThreadSummaryProgress.Phase.waitingForModel, .paused, .retry(.now)] {
            XCTAssertFalse(progress(phase).showsSpinner)
        }
        let active = progress(.generating)
        XCTAssertEqual(active.readerStatus, "0 of 1 ready · Summarizing…")
        XCTAssertTrue(active.showsSpinner)
        client.state.threadSummaryProgress = active
        try await render(Reader(message: message).environmentObject(client).environmentObject(desk),
                         width: 720, height: 480, name: "Writing an email summary")
        try await render(Reader(message: message).environmentObject(client).environmentObject(desk),
                         width: 460, height: 480, name: "Summary progress beside compact Details")
    }

    func testForegroundHandoffRequiresExclusiveStoreOwnershipAndIsolatesLibraries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Shared")
        let other = root.appendingPathComponent("Other")
        var worker: AlertStoreLease? = try XCTUnwrap(AlertStoreLease.acquire(in: library))
        XCTAssertFalse(try AlertStoreLease.foregroundRequested(in: library))
        do {
            let foreground = try XCTUnwrap(AlertStoreLease.claimForeground(in: library))
            defer { withExtendedLifetime(foreground) {} }
            XCTAssertTrue(try AlertStoreLease.foregroundRequested(in: library))
            XCTAssertFalse(try AlertStoreLease.foregroundRequested(in: other))
            XCTAssertNil(try AlertStoreLease.claimForeground(in: library))
            XCTAssertNotNil(worker)
            XCTAssertNil(try AlertStoreLease.acquire(in: library))
            worker = nil
            let owner = try XCTUnwrap(AlertStoreLease.acquire(in: library))
            try withExtendedLifetime(owner) {
                let second = try AlertStoreLease.acquire(in: library)
                XCTAssertNil(second)
            }
        }
        XCTAssertFalse(try AlertStoreLease.foregroundRequested(in: library))
        XCTAssertNotNil(try AlertStoreLease.acquire(in: library))
    }

    func testBackgroundServiceYieldsToForegroundOutsideItsOwnBundle() async throws {
        let products = Bundle(for: ScreenTests.self).bundleURL.deletingLastPathComponent()
        let helper = products.appendingPathComponent("Daymail.app/Contents/Library/LoginItems/DaymailMailService.app/Contents/MacOS/DaymailMailService")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path), "Build the Daymail scheme with its embedded service.")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tag = SHA256.hash(data: Data(directory.standardizedFileURL.path.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        let domain = MailAlertService.mainID + ".fixture." + tag
        let helperDomain = MailAlertService.id + ".fixture." + tag
        let defaults = UserDefaults.standard
        defaults.setPersistentDomain([MailAlertService.enabledKey: true, MailAlertService.backgroundKey: true], forName: domain)
        defaults.setPersistentDomain(["backgroundRegistrationApproved": true], forName: helperDomain)
        defaults.synchronize()
        defer {
            defaults.removePersistentDomain(forName: domain)
            defaults.removePersistentDomain(forName: helperDomain)
        }

        let service = Process()
        service.executableURL = helper
        let sessionKeys = ["HOME", "USER", "LOGNAME", "TMPDIR", "PATH", "LANG", "LC_CTYPE", "__CF_USER_TEXT_ENCODING"]
        service.environment = ProcessInfo.processInfo.environment.filter { sessionKeys.contains($0.key) }
        // The test runner represents a new owner outside the service's installation.
        service.arguments = ["--daymail-data-directory", directory.path, "--daymail-alert-main-pid", String(getpid())]
        try service.run()
        defer { if service.isRunning { service.terminate(); service.waitUntilExit() } }
        let database = directory.appendingPathComponent("Mail.sqlite")
        for _ in 0..<100 where service.isRunning && !FileManager.default.fileExists(atPath: database.path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: database.path))
        XCTAssertNil(try AlertStoreLease.acquire(in: directory))
        let claim = try XCTUnwrap(AlertStoreLease.claimForeground(in: directory))
        defer { withExtendedLifetime(claim) {} }
        for _ in 0..<60 where service.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        guard !service.isRunning else { return XCTFail("The previous service kept its listener.") }
        XCTAssertEqual(service.terminationStatus, 0)
        var owner: AlertStoreLease?
        for _ in 0..<30 where owner == nil {
            owner = try AlertStoreLease.acquire(in: directory)
            if owner == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertNotNil(owner, "The old background worker kept the library locked.")
    }

    func testAlertPreferencesUseStandardDefaultsInMainAppAndIsolateTestStores() {
        let main = MailAlertService.mainID
        let helper = MailAlertService.id
        XCTAssertNil(MailAlertService.defaultsSuite(forHost: main, fixtureTag: nil))
        XCTAssertEqual(MailAlertService.defaultsSuite(forHost: helper, fixtureTag: nil), main)
        XCTAssertEqual(MailAlertService.defaultsSuite(forHost: nil, fixtureTag: nil), main)
        for host in [main, helper] {
            XCTAssertEqual(MailAlertService.defaultsSuite(forHost: host, fixtureTag: "synthetic"), main + ".fixture.synthetic")
        }
    }

    func testCompactNotificationReaderInLightAndDark() async throws {
        let source = MiniMailSource(load: { _, _ in XCTFail("The test alert has no mailbox"); throw CancellationError() },
                                    refresh: { _ in XCTFail("The test alert has no verdict updates"); return nil },
                                    confirmLink: { _, _ in true })
        let reader = MiniMailReader(id: NotificationSample.id, accountID: nil, source: source,
                                    seeInDaymail: {}, compose: { _ in })
        try await renderInBothAppearances(reader, width: 510, height: 430, name: "Notification preview")
    }

    func testPrintProofFloatingPreviewCampaignScreen() async throws {
        var proof = MessageItem()
        proof.id = "press-proof-ready"
        proof.accountID = "field-notes-studio"
        proof.subject = "Your press proof is ready"
        proof.sender = "Iris Vale"
        proof.senderAddress = "iris@alderpress.example"
        proof.date = Date(timeIntervalSince1970: 1_791_971_400)
        proof.body = "Hi Rowan,\n\nThe six-page proof is on the press table. The uncoated moss-green cover is ready for Friday’s run.\n\nIris"
        proof.riskBand = .safe
        var loaded = false
        let source = MiniMailSource(load: { id, account in
            XCTAssertEqual(id, proof.id)
            XCTAssertEqual(account, proof.accountID)
            loaded = true
            return proof
        }, refresh: { _ in nil }, confirmLink: { _, _ in true })
        let preview = MiniMailPanel()
        defer { preview.dismiss() }
        preview.show(id: proof.id, accountID: proof.accountID, source: source, seeInDaymail: { _ in
            XCTFail("Capturing a preview must leave its message open")
        })
        let panel = try XCTUnwrap(NSApplication.shared.windows.first {
            $0.isVisible && $0.identifier?.rawValue == "notification.preview"
        } as? NSPanel)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertEqual(panel.title, "Daymail Preview")
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setContentSize(NSSize(width: 510, height: 296))
        let frame = try XCTUnwrap(panel.contentView?.superview)
        try await waitForReader("the synthetic proof notice in the floating reader") { loaded }
        frame.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        frame.displayIfNeeded()
        try exportScreenshot(of: frame, rect: frame.bounds, name: "Press proof floating preview dark", doubleResolution: true)
    }

    /// The default exercises the composer without a network connection. Explicit opt-in runs one
    /// subscription turn with the local model on the Mac and the same synthetic source message.
    func testCodexComposerPresentsSuggestionBeforeInsertion() async throws {
        let live = ProcessInfo.processInfo.environment["DAYMAIL_LIVE_CODEX_REPLY_UI"] == "1"
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "DaymailReplyUI-" + UUID().uuidString)
        let aiDirectory = directory.appending(path: "Intelligence")
        try manager.createDirectory(at: aiDirectory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        if live {
            let installed = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "Daymail/Intelligence/Models")
            try manager.createSymbolicLink(at: aiDirectory.appending(path: "Models"), withDestinationURL: installed)
        }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
        try await client.perform(.start)
        if !live {
            let fixture = SyntheticReplyProvider()
            client.intelligence = try IntelligenceEngine(directory: aiDirectory,
                embedded: EmbeddedModel(directory: directory), local: fixture, cloud: OpenAIAnalysis(), codex: fixture)
        }
        var account = AccountSettings()
        account.mode = .codex
        account.name = "Synthetic reply UI"
        account.address = "owner@daymail-fixture.invalid"
        try await client.storeAccount(account)
        let source = RemoteMessage(uid: 1, subject: "Invoice review", sender: "Quin Zorven <sender@daymail-fixture.invalid>",
            date: .now, text: "Can you review the invoice tomorrow? Reference QX-81942. Thank you, Quin Zorven.")
        let location = MailLocation(try XCTUnwrap(UUID(uuidString: account.id)), "INBOX", 1, 1)
        let id = try await client.cache(source, in: location, body: true, historical: true)
        var draft = ComposeDraft()
        draft.inReplyToID = id
        draft.accountID = account.id
        draft.to = source.sender
        draft.subject = "Re: " + source.subject
        let editor = ComposeEditor(draft: draft)
        editor.panelOpen = true
        let task = try XCTUnwrap(editor.requestReply("", using: client))
        await task.value
        XCTAssertNil(editor.failure?.message)
        let proposal = try XCTUnwrap(editor.turns.first)
        XCTAssertFalse(proposal.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertEqual(editor.draft, draft)
        XCTAssertTrue(editor.panelOpen)
        try await render(Composer(editor: editor).environmentObject(client), width: 940, height: 600,
                         name: "Codex suggestion before insertion")
        XCTAssertEqual(client.state.cloudPayloads.map(\.title), ["Codex CLI"])
        XCTAssertEqual(client.state.spending, 0)
        let receipt = try XCTUnwrap(client.state.cloudPayloads.first)
        for value in ["Quin", "Zorven", "daymail-fixture.invalid", "QX-81942", id, account.id] {
            XCTAssertFalse(receipt.detail.localizedCaseInsensitiveContains(value))
        }
    }

    func testConversationMapJumpsToTheSentCardAndPreservesTheMailboxSelection() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        var account = AccountSettings()
        account.address = "jordan@example.org"
        client.state.accounts = [AccountMailbox(settings: account)]
        let notes = [
            "Hi Jordan,\n\nCan we review the project schedule on Tuesday morning?",
            "Tuesday at ten works for me. I’ll send the revised milestones before we meet.",
            "Thanks. Could you also include a date for the first draft?",
            "I’ve added the first draft for Thursday. We’ll have two days to review it.",
            "That gives us enough time. See you on Tuesday!",
            "See you then. I’ve sent the invitation.",
        ]
        let items: [MessageItem] = notes.enumerated().map { index, note in
            let number = index + 1
            var message = MessageItem()
            message.accountID = account.id
            message.id = "synthetic-\(number)"
            message.subject = "Project schedule"
            message.isConversationSent = number.isMultiple(of: 2)
            message.sender = message.isConversationSent ? "Jordan Lee" : "Alex Chen"
            message.senderAddress = message.isConversationSent ? "jordan@example.org" : "alex@example.net"
            message.recipients = message.isConversationSent ? "alex@example.net" : "jordan@example.org"
            if number == 1 {
                message.sender = "Casey Hill"
                message.senderAddress = "casey@example.net"
            }
            if number == notes.count {
                message.recipients = "casey@example.net"
                message.savedMessageSummary = "Confirmed."
            }
            message.folder = message.isConversationSent ? "Sent" : "INBOX"
            message.body = note
            message.date = Date(timeIntervalSince1970: Double(1_700_000_000 + 900 * number))
            return message
        }
        var anchor = items[2]
        anchor.body = ""
        anchor.bodyLoadError = "This body is currently unavailable."
        client.state.selected = anchor
        client.state.threadSummaryProgress = ThreadSummaryProgress(conversationID: anchor.conversationID, completed: 1,
                                                                  total: items.count, promoted: 5, phase: .queued(ahead: 2))
        client.state.modelInstalled = true
        var loaded = Set<String>()
        let displayedPosition = Mutex<Int?>(nil)
        let reader = ConversationReader(anchor: anchor, messages: items) { id in
            loaded.insert(id)
            return try XCTUnwrap(items.first { $0.id == id })
        }.environmentObject(client).environmentObject(desk)
            .onPreferenceChange(ConversationPositionKey.self) { index in displayedPosition.withLock { $0 = index } }
        let healthy = ConversationReader(anchor: items[2], messages: items) { id in
            try XCTUnwrap(items.first { $0.id == id })
        }.environmentObject(client).environmentObject(desk)
        try await render(healthy, width: 720, height: 540, name: "Numbered conversation map", appearance: .aqua)
        try await render(healthy, width: 720, height: 740, name: "Numbered conversation map dark", appearance: .darkAqua)
        try await render(healthy, width: 365, height: 540, name: "Compact conversation map", appearance: .darkAqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let lookedUp = Mutex<Set<String>>([])
        let host = NSHostingView(rootView: reader.environment(\.phonebookLookup, { address, _ in
            lookedUp.withLock { _ = $0.insert(address) }
            return .match(PhonebookContact(name: address, jobTitle: "Design lead", organization: "Example Studio"))
        }))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()

        func timeline(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > 300 { return scroll }
            return view.subviews.lazy.compactMap { timeline(in: $0) }.first
        }
        func waitUntil(_ condition: () throws -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            repeat {
                host.layoutSubtreeIfNeeded()
                if try condition() { return true }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            return false
        }
        let visible = try await waitUntil { timeline(in: host) != nil && lookedUp.withLock { !$0.isEmpty } }
        XCTAssertTrue(visible)
        XCTAssertFalse(loaded.contains(anchor.id), "An unavailable anchor waits for explicit Retry.")
        let sidebar = try XCTUnwrap(descendant(NSScrollView.self, in: host) { (200...300).contains($0.bounds.width) })
        let document = try XCTUnwrap(sidebar.documentView)
        func waitForLayout(of document: NSView) async throws -> Bool {
            var previousHeight: CGFloat = 0
            var settledLayouts = 0
            return try await waitUntil {
                let height = document.bounds.height
                settledLayouts = height == previousHeight ? settledLayouts + 1 : 0
                previousHeight = height
                return settledLayouts >= 4
            }
        }
        let settled = try await waitForLayout(of: document)
        XCTAssertTrue(settled, "The fixture contact and its cached profile should finish loading.")
        sidebar.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.minY + 8))
        sidebar.reflectScrolledClipView(sidebar.contentView)
        let sidebarOffset = sidebar.documentVisibleRect.minY
        let sidebarHeight = document.bounds.height
        XCTAssertGreaterThan(sidebarOffset, document.bounds.minY)
        func checkSidebar(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(lookedUp.withLock { $0 }, Set(["alex@example.net"]), file: file, line: line)
            XCTAssertEqual(sidebar.documentVisibleRect.minY, sidebarOffset, accuracy: 1, file: file, line: line)
            XCTAssertEqual(sidebar.documentView?.bounds.height ?? 0, sidebarHeight, accuracy: 1, file: file, line: line)
        }
        func attachReader(_ name: String) throws {
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: image, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        window.makeKey()
        func jump(_ digit: String, keyCode: UInt16) throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.command, .option], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: digit, charactersIgnoringModifiers: digit, isARepeat: false, keyCode: keyCode))
            XCTAssertTrue(window.performKeyEquivalent(with: key), "The map should handle the shortcut for message \(digit).")
        }
        try jump("1", keyCode: 18)
        let reachedNewest = try await waitUntil {
            guard loaded.contains(items[5].id), let scroll = timeline(in: host), let document = scroll.documentView else { return false }
            return abs(document.bounds.minY - scroll.documentVisibleRect.minY) < 3
        }
        XCTAssertTrue(reachedNewest, "The first shortcut should jump to the newest sent email at the top.")
        checkSidebar()
        try attachReader("Thread before scrolling")
        let counterAtNewest = try await waitUntil { displayedPosition.withLock { $0 == 1 } }
        XCTAssertTrue(counterAtNewest, "The inspector should show message 1 after the jump.")
        let mainScroll = try XCTUnwrap(timeline(in: host))
        let timelineSettled = try await waitForLayout(of: XCTUnwrap(mainScroll.documentView))
        XCTAssertTrue(timelineSettled)
        let start = mainScroll.documentVisibleRect.minY
        // The left gutter stays in the timeline as buttons and mail bodies pass underneath.
        let gutter = mainScroll.convert(NSPoint(x: mainScroll.bounds.minX + 4, y: mainScroll.bounds.midY), to: nil)
        let screenPoint = window.convertPoint(toScreen: gutter)
        let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        var delivered = 0
        var eventLocation = NSPoint.zero
        func wheel(_ phase: CGScrollPhase, pixels: Int32) throws {
            let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                                 wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0))
            cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            cgEvent.location = CGPoint(x: screenPoint.x, y: screenTop - screenPoint.y)
            cgEvent.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
            cgEvent.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
            let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
            window.sendEvent(event)
            delivered += 1
            eventLocation = event.locationInWindow
        }
        try wheel(.began, pixels: -12)
        try await Task.sleep(for: .milliseconds(50))
        let gestureDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        let distance = mainScroll.bounds.height * 1.5
        repeat {
            try wheel(.changed, pixels: -Int32(distance))
            try await Task.sleep(for: .milliseconds(100))
        } while mainScroll.documentVisibleRect.minY - start < distance && ContinuousClock.now < gestureDeadline
        let offsetDuringGesture = mainScroll.documentVisibleRect.minY
        try wheel(.ended, pixels: 0)
        let scrolled = try await waitUntil { mainScroll.documentVisibleRect.minY - start > mainScroll.bounds.height }
        XCTAssertTrue(scrolled, "Wheel offsets \(start), \(offsetDuringGesture), \(mainScroll.documentVisibleRect.minY); "
                      + "\(delivered) events at \(eventLocation), intended point \(gutter).")
        let counterAdvanced = try await waitUntil { displayedPosition.withLock { ($0 ?? 0) > 1 } }
        XCTAssertTrue(counterAdvanced, "The visible index should follow the wheel gesture.")
        checkSidebar()
        try attachReader("Thread after scrolling")
        try jump("6", keyCode: 22)
        func reachedLastCard() -> Bool {
            guard loaded.contains(items[0].id), let scroll = timeline(in: host), let document = scroll.documentView else { return false }
            return abs(document.bounds.maxY - scroll.documentVisibleRect.maxY) < 3
        }
        let jumped = try await waitUntil(reachedLastCard)
        XCTAssertTrue(jumped, "The sixth shortcut should reach the oldest email at the bottom.")
        checkSidebar()
        XCTAssertEqual(client.state.selected?.id, anchor.id)
        // Folding the map should bring the existing contact into view without navigating.
        func clickMapHeading() throws {
            let top = document.isFlipped ? document.bounds.minY + 28 : document.bounds.maxY - 28
            let heading = NSPoint(x: document.bounds.minX + 64, y: top)
            try click(at: document.convert(heading, to: nil), in: window)
        }
        try clickMapHeading()
        let folded = try await waitUntil { document.bounds.height < sidebarHeight - 80 }
        XCTAssertTrue(folded)
        XCTAssertEqual(client.state.selected?.id, anchor.id)
        try clickMapHeading()
        let unfolded = try await waitUntil { abs(document.bounds.height - sidebarHeight) <= 1 }
        XCTAssertTrue(unfolded)
        window.setContentSize(NSSize(width: 365, height: 480))
        let stayedAtLast = try await waitUntil { reachedLastCard() && sidebar.window == nil }
        XCTAssertTrue(stayedAtLast)
        let details = NSPoint(x: host.bounds.maxX - 40, y: host.isFlipped ? host.bounds.minY + 21 : host.bounds.maxY - 21)
        let visibleWindows = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
        try click(at: host.convert(details, to: nil), in: window)
        func detailsWindow() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && !visibleWindows.contains($0.windowNumber) }
        }
        let opened = try await waitUntil { detailsWindow() != nil }
        XCTAssertTrue(opened)
        let panel = try XCTUnwrap(detailsWindow())
        let surface = try XCTUnwrap(panel.contentView?.superview)
        surface.layoutSubtreeIfNeeded()
        try exportScreenshot(of: surface, rect: surface.bounds, name: "Compact Details popover", doubleResolution: false)
        let firstRow = NSPoint(x: surface.bounds.midX, y: surface.isFlipped ? surface.bounds.minY + 126 : surface.bounds.maxY - 126)
        try click(at: surface.convert(firstRow, to: nil), in: panel)
        let picked = try await waitUntil { !panel.isVisible && !reachedLastCard() }
        XCTAssertTrue(picked, "Picking a numbered message in Details should dismiss the popover and scroll the reader.")
        XCTAssertEqual(client.state.selected?.id, anchor.id)
    }

    func testConversationFoldsEmbeddedHistoryAndCanShowTheFullReply() async throws {
        let suite = "Daymail.QuoteTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        var first = MessageItem()
        first.id = "quote-original"
        first.subject = "Interview time"
        first.body = "Does Thursday work?"
        var reply = MessageItem()
        reply.id = "quote-reply"
        reply.subject = "Re: Interview time"
        reply.body = "Thursday works.\n\nOn Monday, Maya wrote:\n> Does Thursday work?"
        reply.htmlBody = """
            <p>Thursday works.</p><div class="gmail_quote"><div class="gmail_attr">On Monday, Maya wrote:</div>
            <blockquote class="gmail_quote">Does Thursday work?</blockquote></div>
            """
        let desk = Desk(client: client)
        func reader(_ messages: [MessageItem]) -> some View {
            ConversationReader(anchor: reply, messages: messages) { id in
                try XCTUnwrap(messages.first { $0.id == id })
            }.environmentObject(client).environmentObject(desk).withFixtureContacts().defaultAppStorage(defaults)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: reader([first, reply]))
        window.contentView = host
        window.orderFront(nil)

        func expectReply(includesHistory: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                host.layoutSubtreeIfNeeded()
                if let web = descendant(WKWebView.self, in: host), web.alphaValue > 0, !web.isLoading,
                   let text = try? await web.evaluateJavaScript("document.body.innerText") as? String,
                   text.contains("Thursday works."), text.contains(first.body) == includesHistory { return }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            let segment = descendant(NSSegmentedControl.self, in: host)?.selectedSegment
            XCTFail("The displayed reply should \(includesHistory ? "include" : "omit") the earlier question (format \(segment ?? -1)).",
                    file: file, line: line)
        }
        func selectFormat(_ segment: Int) throws {
            let picker = try XCTUnwrap(descendant(NSSegmentedControl.self, in: host))
            picker.selectedSegment = segment
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        }
        try await expectReply(includesHistory: false)
        try clickControlAboveBody(in: host, window: window)
        try await expectReply(includesHistory: true)

        try selectFormat(2)
        try await waitForReader("plain-text reply") { self.descendant(WKWebView.self, in: host) == nil }
        try selectFormat(0)
        try await expectReply(includesHistory: true)
        try clickControlAboveBody(in: host, window: window)
        try await expectReply(includesHistory: false)

        host.rootView = reader([reply])
        try await expectReply(includesHistory: true)
    }

    func testPlainTextReplyRefoldsAfterItsBodyChanges() async throws {
        var mail = MessageItem()
        mail.subject = "Re: Planning"
        let earlier = "The schedule is ready for review."
        let quote = String(repeating: "> " + earlier + "\n", count: 160)
        mail.body = "Friday works.\n\nOn Monday, Alex wrote:\n" + quote
        func body(_ item: MessageItem, expanded: Bool = false) -> some View {
            MessageBody(message: item, display: .constant(MessageDisplayState(showsQuotedHistory: expanded)),
                        compose: { _ in }, earlierSnippet: earlier)
                .frame(width: 330).fixedSize(horizontal: false, vertical: true)
        }
        let host = NSHostingView(rootView: body(mail))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        try await waitForReader("folded plain reply") { (20..<140).contains(host.fittingSize.height) }
        host.rootView = body(mail, expanded: true)
        try await waitForReader("full quoted correspondence") { host.fittingSize.height > 1_000 }
        mail.body = String(repeating: "Current agenda: review the project dates.\n", count: 160)
        host.rootView = body(mail)
        try await waitForReader("current unquoted message in full") { host.fittingSize.height > 2_500 }
    }

    func testProfilesInSingleMessageReaderAndNewDraftAcrossThreads() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
        try await client.perform(.start)
        var account = AccountSettings()
        account.address = "owner@office.example"
        try await client.storeAccount(account)
        let accountID = try XCTUnwrap(UUID(uuidString: account.id))
        let recruiter = ProfileParticipant(address: "maya@agency.example", displayName: "Maya",
                                          detail: "Recruiter, Agency")
        let news = ProfileParticipant(address: "updates@agency.example", displayName: "Agency Weekly",
                                      kind: .newsletter)
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        func cache(_ uid: UInt32, from person: ProfileParticipant, subject: String) async throws -> String {
            let from = "\(person.displayName) <\(person.address)>"
            let message = RemoteMessage(uid: uid, subject: subject, sender: from, to: [account.address],
                    date: date.addingTimeInterval(Double(uid) * 86400), messageID: "<m\(uid)@agency.example>",
                    text: subject + " from " + person.displayName)
            return try await client.cache(message, in: MailLocation(accountID, "INBOX", 1, uid),
                                          body: true, historical: true)
        }
        let first = try await cache(1, from: recruiter, subject: "Interview availability")
        let later = try await cache(2, from: recruiter, subject: "A new opportunity")
        let issue = try await cache(3, from: news, subject: "Issue 14")
        for job in try await client.repository.profileIndexBatch(limit: 10) {
            _ = try await client.repository.finishProfileIndex(job, participants: [job.message.id == issue ? news : recruiter])
        }
        for _ in 0..<2 {
            let pending = try await client.repository.nextProfileSummary(now: .now, cachedOnly: true)
            let job = try XCTUnwrap(pending)
            let stored = try await client.repository.finishProfileSummary(job, summary: job.message.id == first
                    ? "Maya asked about your interview availability." : "Maya shared a new role.")
            XCTAssertTrue(stored)
        }
        _ = try await client.repository.refreshProfileStatistics(now: date.addingTimeInterval(4 * 86400))

        let desk = Desk(client: client)
        func open(_ id: String) async throws -> MessageItem {
            try await client.perform(.open(id))
            let message = try XCTUnwrap(client.state.selected)
            XCTAssertEqual(message.id, id)
            return message
        }
        let firstMessage = try await open(first)
        let firstProfile = try await client.senderProfile(accountID: account.id, address: recruiter.address, selectedMessageID: first)
        XCTAssertEqual(firstProfile?.history.count, 0)
        try await render(Reader(message: firstMessage).environmentObject(client).environmentObject(desk),
                         width: 820, height: 560, name: "First contact profile")

        let laterMessage = try await open(later)
        XCTAssertEqual(client.state.conversation.count, 1)
        let laterProfile = try await client.senderProfile(accountID: account.id, address: recruiter.address, selectedMessageID: later)
        XCTAssertEqual(laterProfile?.history.map(\.sourceID), [first])
        try await render(Reader(message: laterMessage).environmentObject(client).environmentObject(desk),
                         width: 820, height: 560, name: "Earlier exchange from another thread")
        // The full reader marked the first message read. Start the profile preview
        // with an unread source so we can verify that the preview leaves it alone.
        try await client.repository.updateFlags(first, read: false, flagged: nil)
        try await render(ProfileSource(accountID: account.id, id: first).environmentObject(client),
                         width: 560, height: 440, name: "Contact history source")
        XCTAssertEqual(client.state.selected?.id, later)
        let firstRecord = try await client.repository.message(first)
        XCTAssertFalse(try XCTUnwrap(firstRecord).read)

        let newsletter = try await open(issue)
        let newsProfile = try await client.senderProfile(accountID: account.id, address: news.address, selectedMessageID: issue)
        XCTAssertEqual(newsProfile?.kind, .newsletter)
        XCTAssertEqual(newsProfile?.statistics?.received, 1)
        XCTAssertTrue(newsProfile?.history.isEmpty == true)
        try await render(Reader(message: newsletter).environmentObject(client).environmentObject(desk),
                         width: 820, height: 560, name: "Publication with daily snapshot")
        try await render(Reader(message: newsletter).environmentObject(client).environmentObject(desk),
                         width: 365, height: 560, name: "Compact profile access")

        var draft = ComposeDraft()
        draft.accountID = account.id
        draft.to = recruiter.address
        draft.cc = news.address
        draft.body = "My unsent draft"
        let editor = ComposeEditor(draft: draft)
        try await render(Composer(editor: editor).environmentObject(client), width: 960, height: 540,
                         name: "New draft with recipient profiles")
        XCTAssertEqual(editor.draft, draft)
        let profile = try await client.senderProfile(accountID: account.id, address: recruiter.address)
        XCTAssertEqual(profile?.history.map(\.sourceID), [later, first])
        editor.draft.cc = ""
        editor.draft.to = news.address
        let switchedRecipient = try await client.senderProfile(accountID: editor.draft.accountID, address: editor.draft.to)
        XCTAssertEqual(switchedRecipient?.statistics?.received, 1)
        XCTAssertTrue(switchedRecipient?.history.isEmpty == true)
        var secondAccount = AccountSettings()
        secondAccount.address = "owner@personal.example"
        try await client.storeAccount(secondAccount)
        editor.draft.accountID = secondAccount.id
        editor.draft.to = recruiter.address
        let switchedAccount = try await client.senderProfile(accountID: editor.draft.accountID, address: editor.draft.to)
        XCTAssertNil(switchedAccount)
        try await render(Composer(editor: editor).environmentObject(client), width: 960, height: 540,
                         name: "Recipient in another account")
        XCTAssertEqual(editor.draft.body, draft.body)

        var sent = laterMessage
        sent.isConversationSent = true
        sent.sender = "Owner Alias <alias@personal.example>"
        sent.recipients = recruiter.address
        sent.cc = "\(news.address), \(account.address), alias@personal.example"
        sent.bccRecipients = "private@other.example"
        XCTAssertEqual(sent.profileAddresses(excluding: account.address), [recruiter.address, news.address, "private@other.example"])
    }

    func testConversationShowsEachSendersRecapAndExpandsContactHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
        try await client.perform(.start)
        var account = AccountSettings()
        account.address = "owner@office.example"
        account.sentFolder = "Sent"
        try await client.storeAccount(account)
        let accountID = try XCTUnwrap(UUID(uuidString: account.id))
        let person = ProfileParticipant(address: "maya@agency.example", displayName: "Maya")
        let recaps = [
            "Maya shared an engineering role.", "Maya shared a design role.",
            "Maya proposed a first interview.", "Maya asked about Thursday morning.",
            "Maya requested a portfolio.", "Maya offered a video call.",
            "Jordan confirmed Thursday at ten.", "Maya sent the interview link."
        ]
        var ids: [String] = []
        for uid: UInt32 in 1...8 {
            let sent = uid == 7
            let subject = uid < 3 ? "Earlier opportunity \(uid)" : "Interview dates"
            let message = RemoteMessage(uid: uid, subject: subject,
                sender: sent ? "Jordan Lee <owner@office.example>" : "\"Maya Chen\" <maya@agency.example>",
                to: [sent ? person.address : account.address], date: Date(timeIntervalSince1970: 1_700_000_000 + Double(uid) * 86400),
                messageID: "<sidebar-\(uid)@agency.example>", references: uid > 3 ? ["<sidebar-3@agency.example>"] : [],
                text: "Synthetic exchange \(uid)")
            let id = try await client.cache(message, in: MailLocation(accountID, sent ? "Sent" : "INBOX", 1, uid),
                                            body: true, historical: true)
            ids.append(id)
        }
        for job in try await client.repository.profileIndexBatch(limit: ids.count) {
            _ = try await client.repository.finishProfileIndex(job, participants: [person])
        }
        for _ in ids {
            let pending = try await client.repository.nextProfileSummary(now: .now, cachedOnly: true)
            let job = try XCTUnwrap(pending)
            _ = try await client.repository.finishProfileSummary(job, summary: "Discussed " + job.message.subject)
        }
        for _ in 0..<20 {
            guard let job = try await client.repository.nextMailSummary(now: .now, cachedOnly: true, includeHistorical: true) else { break }
            let summary: String
            switch job {
            case .message(let work): summary = recaps[try XCTUnwrap(ids.firstIndex(of: work.message.id))]
            case .conversation: summary = "Maya proposed interview dates for the new role."
            }
            _ = try await client.repository.finishMailSummary(job, summary: summary)
        }
        try await client.perform(.open(ids[7]))
        let anchor = try XCTUnwrap(client.state.selected)
        XCTAssertEqual(client.state.conversation.count, 6)
        XCTAssertEqual(anchor.readerRecap(modelInstalled: false), recaps.last)
        XCTAssertEqual(anchor.savedConversationSummary, "Maya proposed interview dates for the new role.")
        XCTAssertEqual(client.state.conversation.map { $0.readerRecap(modelInstalled: true) }, Array(recaps.suffix(6)))
        XCTAssertEqual(client.state.conversation.suffix(2).map(\.readerSender), ["Jordan Lee", "Maya Chen"])
        XCTAssertTrue(client.state.conversation.allSatisfy { $0.body.isEmpty })
        var pending = anchor
        pending.savedMessageSummary = nil
        pending.snippet = "Hi Jordan, many thanks for getting back to me."
        pending.body = pending.snippet + "\nOn Monday, Jordan wrote: …"
        XCTAssertTrue(pending.awaitsReaderRecap)
        XCTAssertEqual(pending.readerRecap(modelInstalled: true), "AI summary pending")
        XCTAssertEqual(pending.readerRecap(modelInstalled: false), "No AI summary available.")
        pending.isServerDraft = true
        XCTAssertFalse(pending.awaitsReaderRecap)
        let reader = Reader(message: anchor).environmentObject(client).environmentObject(Desk(client: client))
        try await render(reader, width: 900, height: 760, name: "Individual interview email recaps")
        var contact = SidebarHistoryPreview.contact
        func history(limit: Int) async throws -> SenderProfileItem {
            let item = try await client.senderProfile(accountID: account.id, address: person.address,
                                                      selectedMessageID: anchor.id, limit: limit)
            return try XCTUnwrap(item)
        }
        let initial = try await history(limit: contact.limit)
        XCTAssertEqual(initial.history.map(\.sourceID), Array(ids[4...6].reversed()))
        XCTAssertTrue(initial.hasMore)
        contact.expand()
        let expanded = try await history(limit: contact.limit)
        XCTAssertEqual(expanded.history.map(\.sourceID), Array(ids[1...6].reversed()))
        XCTAssertTrue(expanded.hasMore)
        contact.expand()
        let all = try await history(limit: contact.limit)
        XCTAssertEqual(all.history.map(\.sourceID), Array(ids.dropLast().reversed()))
        XCTAssertFalse(all.hasMore)
        contact.collapse()
        let collapsed = try await history(limit: contact.limit)
        XCTAssertEqual(collapsed.history, initial.history)

        var map = SidebarHistoryPreview.conversation
        let messages = ConversationReader(anchor: anchor, messages: client.state.conversation) { id in
            try await client.conversationMessage(id, anchorID: anchor.id)
        }.messages
        let current = try XCTUnwrap(messages.firstIndex { $0.id == anchor.id })
        XCTAssertEqual(current, 0)
        XCTAssertEqual(messages[map.indices(around: current, total: messages.count)].map(\.id), Array(ids[3...7].reversed()))
        map.expand()
        XCTAssertTrue(map.isExpanded)
        XCTAssertEqual(messages[map.indices(around: current, total: messages.count)].map(\.id), Array(ids[2...7].reversed()))
        map.collapse()
        XCTAssertFalse(map.isExpanded)
        XCTAssertEqual(map.indices(around: 0, total: messages.count), 0..<5)
        XCTAssertEqual(map.indices(around: 0, total: 0), 0..<0)
        XCTAssertEqual(client.state.selected?.id, anchor.id)
    }

    func testPrintProofContextCampaignScreens() async throws {
        // This deterministic provider only returns the sample reply when the normal composer
        // actually receives both details as saved interactions from other conversations.
        struct ProofReply: LocalInference, CloudAnalysis {
            struct Input: Decodable {
                let messages: [PreparedEvidence]
                let replyContext: ReplyContext?
            }
            static let instruction = "Lead with the deadline. Keep it to two sentences."
            static let original = "Hi Iris,\n\nI’ll send one six-page PDF by noon on Thursday. We’ll use the uncoated moss-green cover for Friday’s run.\n\nThanks,\nRowan"
            static let revised = "By noon Thursday, I’ll send the six-page PDF. Please book Friday’s run with the uncoated moss-green cover."
            func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
                let request = try JSONDecoder().decode(Input.self, from: Data(input.utf8))
                let messages = request.messages
                let notes = messages.filter { $0.savedNoteKind == .contactInteraction }
                let pdf = try XCTUnwrap(notes.first { $0.body.contains("one six-page PDF") })
                let stock = try XCTUnwrap(notes.first { $0.body.contains("uncoated moss-green cover") })
                let target = try XCTUnwrap(messages.last { $0.isReplyTarget == true })
                XCTAssertFalse(target.body.contains("six-page"))
                XCTAssertFalse(target.body.contains("moss-green"))
                let reply: String
                if let refinement = request.replyContext {
                    XCTAssertEqual(refinement.instruction, Self.instruction)
                    XCTAssertEqual(refinement.turns.last?.body, Self.original)
                    reply = Self.revised
                } else {
                    reply = Self.original
                }
                let data = try JSONSerialization.data(withJSONObject: ["text": reply, "uncertain": false,
                    "references": [pdf.reference, stock.reference, target.reference]])
                return String(decoding: data, as: UTF8.self)
            }
            func respond(to request: SanitizedAnalysisRequest, key: String) async throws -> CloudReply {
                XCTFail("The offline campaign fixture must never dispatch a cloud request")
                throw IntelligenceError.unsafe
            }
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
        try await client.perform(.start)
        client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "FixtureAI"),
            embedded: EmbeddedModel(directory: directory), local: ProofReply(), cloud: ProofReply())
        var account = AccountSettings()
        account.name = "Field Notes Studio"
        account.address = "rowan@fieldnotes.example"
        account.mode = .local
        account.sentFolder = "Sent"
        try await client.storeAccount(account)
        let accountID = try XCTUnwrap(UUID(uuidString: account.id))
        let iris = ProfileParticipant(address: "iris@alderpress.example", displayName: "Iris Vale",
                                      detail: "Production editor at Alder Press")
        let exchange = [
            ("Friday press slot", "I can hold Friday’s press slot for the field guide. When will the proofs be ready?",
             "Iris offered Friday’s press slot for the field guide."),
            ("Re: Friday press slot", "Thursday by noon works for us. I’ll have the revised pages ready.",
             "Rowan promised the revised proofs by noon Thursday."),
            ("Proof delivery", "Please combine the six proof pages into one PDF so I can check the spreads in order.",
             "Iris requested one six-page PDF for the proof check."),
            ("Cover stock", "The moss-green sample is the one. Let’s keep the cover uncoated so the paper grain shows.",
             "Iris chose the uncoated moss-green cover for the field guide."),
            ("Re: Friday press slot", "Hi Rowan,\n\nThe press slot is ours. Can you confirm the file format and cover finish before I book Friday’s run?\n\nThanks,\nIris",
             "Iris needs the file format and cover finish before booking Friday’s run.")
        ]
        let recap = "Friday’s press slot is on hold. Rowan promised proofs by noon Thursday. Iris needs the file format and cover finish to book the run."
        var ids: [String] = []
        var notes: [String: String] = [:]
        let assessment = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":true,"category":"Work","explanation":"Routine print production correspondence.","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
        for (index, turn) in exchange.enumerated() {
            let uid = UInt32(index + 1)
            let sent = index == 1
            let mail = RemoteMessage(uid: uid, subject: turn.0,
                sender: sent ? "Rowan Bell <\(account.address)>" : "Iris Vale <\(iris.address)>",
                to: [sent ? iris.address : account.address],
                date: Date(timeIntervalSince1970: 1_791_798_000 + Double(index) * 18_000),
                messageID: "<proof-\(uid)@alderpress.example>",
                references: index == 1 || index == 4 ? ["<proof-1@alderpress.example>"] : [], text: turn.1)
            let id = try await client.cache(mail, in: MailLocation(accountID, sent ? "Sent" : "INBOX", 1, uid), body: true, historical: true)
            try await client.repository.analyze(id, result: assessment, attention: true, review: false, riskBand: .safe)
            ids.append(id)
            notes[id] = turn.2
        }
        for job in try await client.repository.profileIndexBatch(limit: ids.count) {
            _ = try await client.repository.finishProfileIndex(job, participants: [iris])
        }
        for _ in ids {
            let pending = try await client.repository.nextProfileSummary(now: .now, cachedOnly: true)
            let job = try XCTUnwrap(pending)
            let note = try XCTUnwrap(notes[job.message.id])
            let stored = try await client.repository.finishProfileSummary(job, summary: note)
            XCTAssertTrue(stored)
        }
        for _ in 0..<(ids.count * 2) {
            guard let job = try await client.repository.nextMailSummary(now: .now, cachedOnly: true, includeHistorical: true) else { break }
            let text: String
            switch job {
            case .message(let turn): text = try XCTUnwrap(notes[turn.message.id])
            case .conversation(let thread): text = thread.singleMessageSummary ?? recap
            }
            let stored = try await client.repository.finishMailSummary(job, summary: text)
            XCTAssertTrue(stored)
        }
        try await client.perform(.open(try XCTUnwrap(ids.last)))
        let selected = try XCTUnwrap(client.state.selected)
        XCTAssertEqual(selected.savedConversationSummary, recap)
        XCTAssertEqual(selected.savedMessageSummary, notes[selected.id])
        XCTAssertEqual(client.state.conversation.count, 3)
        let profile = try await client.senderProfile(accountID: account.id, address: iris.address, selectedMessageID: selected.id, limit: 3)
        XCTAssertEqual(profile?.history.prefix(2).map(\.subject), ["Cover stock", "Proof delivery"])
        let desk = Desk(client: client)
        try await render(Reader(message: selected).environmentObject(client).environmentObject(desk),
                         width: 900, height: 760, name: "Press proof recap dark", appearance: .darkAqua)
        let messages = client.state.conversation
        XCTAssertEqual(messages.map(\.readerSender), ["Iris Vale", "Rowan Bell", "Iris Vale"])
        XCTAssertEqual(messages.map(\.savedMessageSummary), messages.map { notes[$0.id] })
        XCTAssertEqual(client.state.threadSummaryProgress?.phase, .complete)
        // The newest reply and the sent message below it are visible in this viewport.
        // A lazy timeline fetches the oldest card only once it approaches the viewport.
        let visibleReply = try XCTUnwrap(messages.dropLast().last)
        var displayedIDs = Set<String>()
        let completeReader = ConversationReader(anchor: selected, messages: messages) { id in
            let body = try await client.conversationMessage(id, anchorID: selected.id)
            XCTAssertFalse(body.body.isEmpty)
            displayedIDs.insert(id)
            return body
        }.environmentObject(client).environmentObject(desk)
            .environment(\.phonebookLookup, { address, _ in
                guard address == "iris@alderpress.example" else { return .noMatch }
                return .match(PhonebookContact(name: "Iris Vale", jobTitle: "Production editor", organization: "Alder Press"))
            })
        try await render(completeReader, width: 940, height: 910, name: "Press proof complete sidebar dark",
                         appearance: .darkAqua, doubleResolution: true, ready: { displayedIDs.contains(visibleReply.id) })
        let history = SenderProfilePanel(accountID: account.id, addresses: [iris.address], message: selected)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(.background)
            .environmentObject(client)
        try await render(history, width: 330, height: 600, name: "Press proof history dark", appearance: .darkAqua)
        if ProcessInfo.processInfo.environment["DAYMAIL_TEST_ARTIFACTS"] != nil {
            try await captureExpandedProofHistory(history)
        }
        try await render(ProfileSource(accountID: account.id, id: ids[3]).background(Color(nsColor: .windowBackgroundColor)).environmentObject(client),
                         width: 560, height: 390, name: "Press proof source dark", appearance: .darkAqua)
        desk.reply(to: selected, mode: .reply)
        guard case .compose(let draft) = desk.sheet else { return XCTFail("Reply should open a composer") }
        let editor = ComposeEditor(draft: draft)
        editor.panelOpen = true
        let generation = try XCTUnwrap(editor.requestReply("", using: client))
        await generation.value
        let suggestion = try XCTUnwrap(editor.turns.first?.body, editor.failure?.message ?? "No reply preview")
        XCTAssertTrue(suggestion.contains("one six-page PDF"))
        XCTAssertTrue(suggestion.contains("uncoated moss-green cover"))
        XCTAssertEqual(editor.draft, draft)
        // Closing the first screenshot’s composer clears its turns. Display a snapshot
        // of the first proposal while the original editor continues the conversation.
        let singleTurn = ComposeEditor(draft: draft)
        singleTurn.panelOpen = true
        singleTurn.receiveReply(suggestion, for: try XCTUnwrap(singleTurn.beginReply(instruction: "")))
        try await render(Composer(editor: singleTurn).environmentObject(client), width: 960, height: 540,
                         name: "Press proof reply dark", appearance: .darkAqua)
        let refinement = try XCTUnwrap(editor.requestReply(ProofReply.instruction, using: client))
        await refinement.value
        XCTAssertEqual(editor.turns.map(\.body), [ProofReply.original, ProofReply.revised])
        XCTAssertEqual(editor.turns.last?.request.instruction, ProofReply.instruction)
        XCTAssertEqual(editor.draft, draft)
        try await render(Composer(editor: editor).environmentObject(client), width: 960, height: 690,
                         name: "Press proof reply revision dark", appearance: .darkAqua, doubleResolution: true)
    }

    private func captureExpandedProofHistory<V: View>(_ history: V) async throws {
        let rect = NSRect(x: 0, y: 0, width: 330, height: 600)
        let contentHeight = Mutex<CGFloat>(0)
        let content = history.withFixtureContacts()
            .frame(width: rect.width).fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                contentHeight.withLock { $0 = height }
            }
            .frame(width: rect.width, height: rect.height, alignment: .topLeading).background(.background)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.close() }
        let host = NSHostingView(rootView: content)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        // The text and disclosure settle at 260 pt in the 330-point fixture.
        // Confirm that the real panel grows when its disclosure is opened.
        try await waitForReader("the collapsed sender history") {
            contentHeight.withLock { (241...280).contains($0) }
        }
        let y = host.isFlipped ? host.bounds.minY + 241 : host.bounds.maxY - 241
        try click(at: host.convert(NSPoint(x: 20, y: y), to: nil), in: window)
        try await waitForReader("the two additional source-linked exchanges") {
            contentHeight.withLock { $0 > 370 }
        }
        // SwiftUI reports the final layout before its disclosure animation
        // has finished drawing the newly revealed source links.
        try await Task.sleep(for: .milliseconds(500))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        try exportScreenshot(of: host, rect: host.bounds, name: "Press proof expanded history dark", doubleResolution: true)
    }

    func testAccountProfileWizardFromSettings() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
        client.environment.appleMailAccounts = { [] }
        client.environment.codexStatus = { .unavailable }
        try await client.perform(.start)
        let provider = SyntheticProfileProvider()
        client.intelligence = try IntelligenceEngine(directory: directory.appending(path: "AI"),
            embedded: EmbeddedModel(directory: directory), local: provider, cloud: provider, codex: provider)
        var account = AccountSettings()
        account.name = "Synthetic"
        account.address = "owner@example.org"
        account.appleMailAccountID = "synthetic"
        account.mode = .local
        account.summaryBasePrompt = "Manual summary"
        account.replyBasePrompt = "Manual reply"
        try await client.storeAccount(account)
        let id = try XCTUnwrap(UUID(uuidString: account.id))
        for (index, text) in ["Hi,\nPlease send me the file by tomorrow.", "Hi,\nPlease let me know when the order arrives."].enumerated() {
            let uid = UInt32(index + 1)
            _ = try await client.cache(RemoteMessage(uid: uid, subject: "Example", sender: account.address,
                date: .now, text: text), in: MailLocation(id, "Sent", 1, uid), body: true, historical: true)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 620),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func openSettings(_ settings: AccountSettings) async throws {
            let host = NSHostingView(rootView: AccountEditor(settings: settings)
                .environmentObject(client).environment(\.accessibilityEnabled, true))
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            if let scroll = descendant(NSScrollView.self, in: host), let document = scroll.documentView {
                document.scrollToVisible(NSRect(x: 0, y: document.bounds.maxY - 5, width: 1, height: 5))
            }
        }
        // SwiftUI form rows can be missing from the scroll view's accessibility
        // children. Hit-test the visible controls in-process, then click the
        // named button's center. This also works on Macs without a Neural Engine.
        func buttonFrame(_ title: String, in surface: NSView, window: NSWindow) -> NSRect? {
            let screen = window.convertToScreen(surface.convert(surface.bounds, to: nil))
            for y in stride(from: screen.minY + 6, to: screen.maxY, by: 12) {
                for x in stride(from: screen.minX + 6, to: screen.maxX, by: 12) {
                    guard let node = surface.accessibilityHitTest(NSPoint(x: x, y: y)) as AnyObject?,
                          node.accessibilityRole?() == .button,
                          node.accessibilityLabel?() == title || node.accessibilityTitle?() == title,
                          node.isAccessibilityEnabled?() == true else { continue }
                    return node.accessibilityFrame?()
                }
            }
            return nil
        }
        func press(_ title: String) async throws {
            // The scan and privacy preview finish asynchronously. A visible
            // button can still be disabled, and the sheet can change windows.
            var ready: (NSWindow, NSView, NSRect)?
            try await waitForReader("enabled button " + title) {
                let current = window.attachedSheet ?? window
                guard let surface = current.contentView else { return false }
                surface.layoutSubtreeIfNeeded()
                guard let bounds = buttonFrame(title, in: surface, window: current) else { return false }
                ready = (current, surface, bounds)
                return true
            }
            let (current, surface, bounds) = try XCTUnwrap(ready, title)
            try exportScreenshot(of: surface, rect: surface.bounds, name: "Profile " + title, doubleResolution: true)
            let point = NSPoint(x: bounds.midX, y: bounds.midY)
            try click(at: current.convertPoint(fromScreen: point), in: current)
        }
        try await openSettings(account)
        try await press("Build Writing Style Guide")
        try await press("Review Privacy")
        try await press("Run on This Mac")
        try await waitForReader("editable guide") {
            guard let surface = window.attachedSheet?.contentView else { return false }
            return self.descendant(NSTextView.self, in: surface) { $0.isEditable && $0.string.contains("Warm and clear.") } != nil
        }
        let surface = try XCTUnwrap(window.attachedSheet?.contentView)
        let editor = try XCTUnwrap(descendant(NSTextView.self, in: surface) { $0.isEditable && $0.string.contains("Warm and clear.") })
        editor.insertText("Edited guide. ", replacementRange: NSRange(location: 0, length: 0))
        try await press("Use in Account Settings")
        try await waitForReader("settings sheet") { window.attachedSheet == nil }
        XCTAssertNil(client.accounts[account.id]?.settings[profile: .writing])
        try await press("Save Account")
        try await waitForReader("guide saved") { client.accounts[account.id]?.settings[profile: .writing] != nil }
        let saved = try XCTUnwrap(client.accounts[account.id]?.settings)
        XCTAssertTrue(saved[profile: .writing]?.contains("Warm and clear.") == true)
        XCTAssertTrue(saved[profile: .writing]?.hasPrefix("Edited guide.") == true)
        XCTAssertEqual(saved.replyBasePrompt, account.replyBasePrompt)
        XCTAssertEqual(saved.summaryBasePrompt, account.summaryBasePrompt)
        try await render(Form { AccountAIContext(settings: .constant(saved), analyze: { _ in }) }.formStyle(.grouped),
                         width: 510, height: 1120, name: "Applied writing guide and manual prompts")

        var support = AccountSettings()
        support.name = "Support"
        support.address = "support@example.org"
        support.appleMailAccountID = "synthetic-support"
        support.mode = .codex
        try await client.storeAccount(support)
        let supportID = try XCTUnwrap(UUID(uuidString: support.id))
        for (index, text) in ["Can you raise the PDF upload limit?", "Could you increase my file size limit?"].enumerated() {
            let uid = UInt32(index + 1)
            _ = try await client.cache(RemoteMessage(uid: uid, subject: "Example", sender: "user@example.org",
                date: .now, text: text + " private-marker"), in: MailLocation(supportID, "INBOX", 1, uid),
                body: true, historical: true)
        }
        try await openSettings(support)
        try await press("Analyze Mailbox")
        try await press("Review Privacy")
        let before = await provider.requests
        XCTAssertEqual(before, 0)
        try await press("Send Counts and Analyze Once")
        try await press("Use in Account Settings")
        try await waitForReader("mailbox settings") { window.attachedSheet == nil }
        try await press("Save Account")
        try await waitForReader("mailbox context saved") { client.accounts[support.id]?.settings[profile: .mailbox] != nil }
        let after = await provider.requests
        XCTAssertEqual(after, 1)
        XCTAssertNil(client.accounts[support.id]?.settings[profile: .writing])
        XCTAssertEqual(client.accounts[account.id]?.settings, saved)
    }

    func testAccountContextSettingsAndReplyComposerRender() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        var account = AccountSettings()
        account.name = "Synthetic project"
        account.address = "project@example.org"
        account.appleMailAccountID = "synthetic-project"
        account.summaryBasePrompt = "This account handles a catalog project. Highlight customer questions and deadlines."
        account.replyBasePrompt = "Use a friendly, concise tone. Ask when project details are missing."
        client.state.accounts = [AccountMailbox(settings: account)]
        try await render(AccountEditor(settings: account).environmentObject(client),
                         width: 510, height: 620, name: "Account context settings")
        try await render(Form { AccountAIContext(settings: .constant(account)) }.formStyle(.grouped),
                         width: 510, height: 620, name: "Summary and reply context fields")
        var draft = ComposeDraft()
        draft.accountID = account.id
        draft.inReplyToID = "synthetic-message"
        draft.to = "sender@example.net"
        draft.subject = "Re: Project question"
        draft.signature = "Synthetic signature"
        draft.originalMessage = OriginalMessage(sender: "Casey", date: Date(timeIntervalSince1970: 1_798_000_000),
                                               body: "Can we discuss the project?\n\n> An earlier question.")
        func composer(_ editor: ComposeEditor) -> some View {
            Composer(editor: editor).environmentObject(client).background(Color(nsColor: .windowBackgroundColor))
        }
        try await render(composer(ComposeEditor(draft: draft)), width: 700, height: 560, name: "Compose closed dark", appearance: .darkAqua)
        try await render(composer(ComposeEditor(draft: draft)), width: 615, height: 470, name: "Compose compact light", appearance: .aqua)

        func conversation() throws -> ComposeEditor {
            let editor = ComposeEditor(draft: draft)
            editor.panelOpen = true
            let first = try XCTUnwrap(editor.beginReply(instruction: ""))
            editor.receiveReply("Hi Casey,\n\nI'd be happy to discuss the project. Which day works for you?", for: first)
            let followUp = try XCTUnwrap(editor.beginReply(instruction: "Make it shorter and suggest Thursday."))
            editor.receiveReply("Hi Casey,\n\nWould Thursday work for a project discussion?", for: followUp)
            return editor
        }
        try await render(composer(conversation()), width: 960, height: 620, name: "Compose conversation light", appearance: .aqua)
        try await render(composer(conversation()), width: 920, height: 620, name: "Compose conversation dark", appearance: .darkAqua)
        try await render(composer(conversation()), width: 800, height: 470, name: "Compose compact conversation", appearance: .darkAqua)
    }

    func testReplyConversationProtectsDraftEditsAndCanUndoReplacement() throws {
        var draft = ComposeDraft()
        draft.inReplyToID = "target"
        draft.body = "I'd like to meet."
        draft.signature = "Avery"
        draft.originalMessage = OriginalMessage(sender: "Casey", date: .now, body: "Are you available?")
        let editor = ComposeEditor(draft: draft)
        let first = try XCTUnwrap(editor.beginReply(instruction: ""))
        editor.receiveReply("Let's meet Thursday.", notices: ["Some source material was unavailable."], for: first)
        let candidate = try XCTUnwrap(editor.turns.last)
        XCTAssertEqual(editor.draft, draft)

        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        XCTAssertTrue(editor.apply(candidate, undoManager: undo))
        undo.endUndoGrouping()
        XCTAssertEqual(editor.draft.body, "Let's meet Thursday.")
        XCTAssertEqual(editor.draft.signature, draft.signature)
        XCTAssertEqual(editor.draft.originalMessage, draft.originalMessage)
        undo.undo()
        XCTAssertEqual(editor.draft, draft)

        let refinement = try XCTUnwrap(editor.beginReply(instruction: "Suggest Friday instead."))
        editor.draft.body = "Friday afternoon works for me."
        editor.receiveReply("Can we meet on Friday?", for: refinement)
        XCTAssertFalse(editor.apply(try XCTUnwrap(editor.turns.last), undoManager: nil))
        XCTAssertEqual(editor.draft.body, "Friday afternoon works for me.")
        editor.panelOpen = false
        editor.panelOpen = true
        XCTAssertEqual(editor.turns.count, 2)

        let retry = try XCTUnwrap(editor.beginReply(instruction: "Mention the afternoon."))
        editor.failReply("Model unavailable.", for: retry)
        XCTAssertEqual(editor.turns.count, 2)
        let pending = try XCTUnwrap(editor.beginReply(instruction: "Mention the afternoon."))
        editor.draft.accountID = "another-account"
        editor.receiveReply("An obsolete suggestion.", for: pending)
        XCTAssertTrue(editor.turns.isEmpty)
        XCTAssertFalse(editor.panelOpen)
        XCTAssertEqual(editor.draft.body, "Friday afternoon works for me.")
    }

    func testStoppedAndTimedOutRepliesCanBeRetriedBeforeProviderReturns() async throws {
        for stopManually in [true, false] {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let client = MailClient(directory: directory)
            var draft = ComposeDraft()
            draft.inReplyToID = "synthetic-parent"
            draft.body = "My own words."
            let editor = ComposeEditor(draft: draft)
            let started = expectation(description: "Provider started")
            let ended = expectation(description: "Composer released the pending reply")
            let observe = editor.$failure.compactMap { $0 }.sink { _ in ended.fulfill() }
            var suspended: CheckedContinuation<ReplySuggestion, Never>?
            let task = try XCTUnwrap(editor.requestReply("Please shorten it.",
                timeout: stopManually ? .seconds(120) : .milliseconds(50), onTimeout: { request in
                    client.recordReplyTimeout(messageID: request.messageID, accountID: request.accountID)
                }) { _ in
                await withCheckedContinuation { continuation in
                    suspended = continuation
                    started.fulfill()
                }
            })
            await fulfillment(of: [started], timeout: 2)
            if stopManually { editor.stopReply(try XCTUnwrap(editor.pending)) }
            await fulfillment(of: [ended], timeout: 2)
            observe.cancel()
            XCTAssertNil(editor.pending)
            XCTAssertTrue(task.isCancelled)
            let failure = try XCTUnwrap(editor.failure)
            XCTAssertTrue(failure.message.contains(stopManually ? "stopped" : "too long"))
            let errors = try await client.recentDiagnostics(errorsOnly: true)
            XCTAssertEqual(errors.map(\.event), stopManually ? [] : ["Reply timed out"])
            let replacement = try XCTUnwrap(editor.beginReply(instruction: failure.request.instruction))
            suspended?.resume(returning: ReplySuggestion(body: "Obsolete", notices: []))
            await task.value
            XCTAssertEqual(editor.pending?.id, replacement.id)
            XCTAssertEqual(editor.pending?.instruction, "Please shorten it.")
            XCTAssertTrue(editor.turns.isEmpty)
            editor.receiveReply("Shorter answer.", for: replacement)
            XCTAssertEqual(editor.turns.last?.body, "Shorter answer.")
            XCTAssertEqual(editor.draft, draft)
        }
    }

    func testRevisingAnOpaqueLegacyDraftKeepsItsEntireOriginalBody() throws {
        var draft = ComposeDraft()
        draft.inReplyToID = "target"
        draft.body = "A handwritten note.\n\n> Quoted words and a signature of unknown origin."
        let editor = ComposeEditor(draft: draft)
        let original = try XCTUnwrap(editor.beginReply(instruction: ""))
        XCTAssertEqual(original.draftBody, "")
        editor.receiveReply("First proposal.", for: original)
        XCTAssertTrue(editor.apply(try XCTUnwrap(editor.turns.last), undoManager: nil))
        XCTAssertEqual(editor.draft.body, "First proposal.\n\n" + draft.body)

        editor.draft.body = "My edited proposal.\n\n" + draft.body
        let followUp = try XCTUnwrap(editor.beginReply(instruction: "Make it shorter."))
        XCTAssertEqual(followUp.draftBody, "My edited proposal.")
        editor.receiveReply("Sounds good.", for: followUp)
        XCTAssertTrue(editor.apply(try XCTUnwrap(editor.turns.last), undoManager: nil))
        XCTAssertEqual(editor.draft.body, "Sounds good.\n\n" + draft.body)
    }

    func testUpperLeftCloseSavesDraftAndDismissesTheSheet() async throws {
        struct SheetHost: View {
            @ObservedObject var desk: Desk
            var body: some View {
                Color.clear.frame(width: 950, height: 680).sheet(item: $desk.sheet) { item in
                    if case let .compose(draft) = item { Composer(draft: draft) }
                }
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        try await client.perform(.start)
        var account = AccountSettings()
        account.address = "owner@daymail-fixture.invalid"
        try await client.storeAccount(account)
        var draft = ComposeDraft()
        draft.accountID = account.id
        draft.to = "recipient@daymail-fixture.invalid"
        draft.body = "Save this synthetic draft."
        let desk = Desk(client: client)
        desk.compose(draft)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 680),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SheetHost(desk: desk).environmentObject(client).withFixtureContacts())
        window.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        let appearDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while (window.attachedSheet?.frame.width ?? 0) < 615 && ContinuousClock.now < appearDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.makeKey()
        try await Task.sleep(for: .milliseconds(350))
        let content = try XCTUnwrap(sheet.contentView)
        let point = content.convert(NSPoint(x: 31, y: content.isFlipped ? 32 : content.bounds.height - 32), to: nil)
        func mouseEvent(_ kind: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0))
        }
        XCTAssertTrue(client.state.drafts.isEmpty)
        let mouseUp = try mouseEvent(.leftMouseUp)
        // AppKit can consume mouse-up inside a control's mouse-down tracking loop.
        NSApp.postEvent(mouseUp, atStart: true)
        sheet.sendEvent(try mouseEvent(.leftMouseDown))
        if NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil {
            sheet.sendEvent(mouseUp)
        }

        let dismissDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while window.attachedSheet != nil && ContinuousClock.now < dismissDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(desk.sheet)
        let saved = try await client.repository.values(ComposeDraft.self, bucket: "draft")
        XCTAssertEqual(saved, [draft])
        XCTAssertTrue(client.state.outbox.isEmpty)
    }

    func testReplySheetWidensForTheAssistantAndFitsTheMinimumWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        var account = AccountSettings()
        account.address = "owner@example.org"
        client.state.accounts = [AccountMailbox(settings: account)]
        var draft = ComposeDraft()
        draft.inReplyToID = "synthetic-message"
        draft.accountID = account.id
        let editor = ComposeEditor(draft: draft)
        let first = try XCTUnwrap(editor.beginReply(instruction: ""))
        editor.receiveReply("Would Thursday work?", for: first)
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 680),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.contentView = NSHostingView(rootView: Color.clear.frame(width: 950, height: 680).sheet(isPresented: .constant(true)) {
            Composer(editor: editor).environmentObject(client).withFixtureContacts()
        })
        parent.orderBack(nil)
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.close()
        }

        func waitUntil(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            repeat {
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            return false
        }
        let presented = try await waitUntil { (parent.attachedSheet?.frame.width ?? 0) >= 615 }
        XCTAssertTrue(presented)
        let sheet = try XCTUnwrap(parent.attachedSheet)
        let closedWidth = sheet.frame.width
        sheet.makeKey()
        editor.panelOpen = true
        let widened = try await waitUntil { sheet.frame.width >= closedWidth + 100 }
        XCTAssertTrue(widened, "Sheet measured \(closedWidth) points closed and \(sheet.frame.width) points open")
        XCTAssertLessThanOrEqual(sheet.frame.width, parent.frame.width)
        editor.instruction = "Make it shorter."
        let focusedPrompt = try await waitUntil { sheet.firstResponder is NSTextView }
        XCTAssertTrue(focusedPrompt, "Opening the assistant should focus its input")
        let commandReturn = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: sheet.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        let submitted = try await waitUntil {
            if !editor.instruction.isEmpty { _ = sheet.performKeyEquivalent(with: commandReturn) }
            return editor.instruction.isEmpty
        }
        XCTAssertTrue(submitted, "Command-Return in the assistant should submit the refinement")
        editor.panelOpen = false
        let collapsed = try await waitUntil { abs(sheet.frame.width - closedWidth) < 2 }
        XCTAssertTrue(collapsed)
    }

    func testEmailReflowsWithTheReadingPaneWhenTheWindowResizes() async throws {
        let suite = "Daymail.ResizeTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        var mail = MessageItem()
        mail.id = "resizable-note"
        mail.subject = "Project update"
        mail.body = String(repeating: "The team will review the project schedule on Thursday. ", count: 16)
        mail.htmlBody = "<p>" + mail.body + "</p>"
        var previous = MessageItem()
        previous.id = "earlier-note"
        previous.body = "Thanks for the update."
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        for style in [MailVisualStyle.original, .reader] {
            defaults.set(style.rawValue, forKey: "mail.lastVisualStyle")
            let messages = style == .original ? [mail] : [previous, mail]
            let reader = ConversationReader(anchor: mail, messages: messages) { id in
                try XCTUnwrap(messages.first { $0.id == id })
            }.environmentObject(client).environmentObject(desk).withFixtureContacts().defaultAppStorage(defaults)
            let host = NSHostingView(rootView: reader)
            window.contentView = host
            window.orderFront(nil)
            var compactHeight: Double?
            var fontSize: Double?
            for width: CGFloat in [520, 1320, 1640, 520] {
                window.setContentSize(NSSize(width: width, height: 700))
                let expectedWidth = width - 48 - (width < 600 ? 0 : 301)
                try await waitForReader("email width at \(width) points in \(style.rawValue)") {
                    host.layoutSubtreeIfNeeded()
                    guard let view = self.descendant(WKWebView.self, in: host) else { return false }
                    return !view.isLoading && view.alphaValue > 0 && abs(view.frame.width - expectedWidth) < 20
                }
                let web = try XCTUnwrap(descendant(WKWebView.self, in: host))
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                var dimensions: [Double]?
                repeat {
                    dimensions = try await web.evaluateJavaScript("""
                        (() => {
                          const p = document.querySelector('#daymail-message p');
                          if (!p || Math.abs(window.innerWidth - \(web.bounds.width)) > 1) return null;
                          const rect = p.getBoundingClientRect();
                          return [rect.width, rect.height, parseFloat(getComputedStyle(p).fontSize)];
                        })()
                        """) as? [Double]
                    if dimensions != nil { break }
                    try await Task.sleep(for: .milliseconds(50))
                } while ContinuousClock.now < deadline
                let sizes = try XCTUnwrap(dimensions, "WebKit did not lay out the message at \(web.bounds.width) points in \(style.rawValue)")
                XCTAssertEqual(sizes[0], Double(web.bounds.width), accuracy: 18)
                if width == 520 {
                    if let compactHeight { XCTAssertEqual(sizes[1], compactHeight, accuracy: 1) }
                    compactHeight = sizes[1]
                } else {
                    XCTAssertLessThan(sizes[1], try XCTUnwrap(compactHeight))
                }
                if let fontSize { XCTAssertEqual(sizes[2], fontSize) }
                fontSize = sizes[2]
            }
        }
    }

    func testReaderRemembersVisualStyleAndKeepsPlainLocalToTheMessage() async throws {
        let suite = "Daymail.ReaderTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        var message = MessageItem()
        message.subject = "A short note"
        message.htmlBody = "<p>A short formatted message.</p><img src='http://127.0.0.1:0/logo.png' alt='Studio logo'>"
        message.body = "Plain alternative."
        func reader(_ message: MessageItem) -> some View {
            Reader(message: message).environmentObject(client).environmentObject(desk).withFixtureContacts()
                .defaultAppStorage(defaults)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var host = NSHostingView(rootView: reader(message))
        window.contentView = host
        window.orderFront(nil)
        func waitForBody(_ matches: (WKWebView?) -> Bool) async throws {
            try await waitForReader("message body") {
                host.layoutSubtreeIfNeeded()
                return matches(self.descendant(WKWebView.self, in: host))
            }
        }
        func choose(_ segment: Int) throws {
            let picker = try XCTUnwrap(descendant(NSSegmentedControl.self, in: host))
            picker.selectedSegment = segment
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        }
        for band in [nil, .safe, .suspicious, .scam] as [TriageBand?] {
            message.id = UUID().uuidString
            message.riskBand = band
            host.rootView = reader(message)
            try await waitForBody { web in
                guard let web else { return false }
                return web.alphaValue > 0 && web.url != nil && !web.isLoading && (15..<200).contains(web.frame.height)
            }
            XCTAssertEqual(descendant(NSSegmentedControl.self, in: host)?.selectedSegment, 0)
        }

        try await waitForReader("Show Images on the flagged message") { self.controlAboveBody(in: host) != nil }
        try clickControlAboveBody(in: host, window: window)
        try await waitForReader("image permission on this message") { self.controlAboveBody(in: host) == nil }
        try choose(1)
        try await waitForReader("saved Reader preference") { defaults.string(forKey: "mail.lastVisualStyle") == "reader" }
        XCTAssertNil(controlAboveBody(in: host))
        try choose(2)
        try await waitForBody { $0 == nil }
        message.riskBand = .safe
        host.rootView = reader(message)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(descendant(NSSegmentedControl.self, in: host)?.selectedSegment, 2)
        XCTAssertEqual(defaults.string(forKey: "mail.lastVisualStyle"), "reader")

        // A new host has no in-memory state from the previous reader.
        message.id = UUID().uuidString
        host = NSHostingView(rootView: reader(message))
        window.contentView = host
        try await waitForBody { $0?.isLoading == false }
        XCTAssertEqual(descendant(NSSegmentedControl.self, in: host)?.selectedSegment, 1)
        try await waitForReader("new message image permission") { self.controlAboveBody(in: host) != nil }
        message.htmlBody = nil
        host.rootView = reader(message)
        try await waitForBody { $0 == nil }
        XCTAssertNil(descendant(NSSegmentedControl.self, in: host))
    }

    func testWebLinksUseUpdatedRiskAndMailtoUsesTheSourceAccount() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let first = AccountSettings(), source = AccountSettings()
        client.state.accounts = [AccountMailbox(settings: first), AccountMailbox(settings: source)]
        let desk = Desk(client: client)
        desk.location = .mail(.accountInbox(accountID: first.id))
        var message = MessageItem()
        message.accountID = source.id
        message.htmlBody = "<p>Message with links.</p>"
        var opened = [URL]()
        func reader(_ message: MessageItem) -> some View {
            Reader(message: message).environmentObject(client).environmentObject(desk).withFixtureContacts()
                .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
        }
        let host = NSHostingView(rootView: reader(message))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await waitForReader("rendered message") {
            host.layoutSubtreeIfNeeded()
            guard let web = self.descendant(WKWebView.self, in: host) else { return false }
            return web.alphaValue > 0 && web.url != nil && !web.isLoading
        }
        let web = try XCTUnwrap(descendant(WKWebView.self, in: host))
        let renderer = try XCTUnwrap(web.navigationDelegate as? MailHTMLRenderer)
        let url = try XCTUnwrap(URL(string: "https://studio.example/receipt"))
        renderer.openLink?(url)
        XCTAssertEqual(opened, [url])
        renderer.openLink?(try XCTUnwrap(URL(string: "mailto:hello@studio.example?subject=My%20receipt")))
        guard case let .compose(draft) = desk.sheet else { return XCTFail("Expected an editable draft") }
        XCTAssertEqual(draft.accountID, source.id)
        XCTAssertEqual(draft.to, "hello@studio.example")
        XCTAssertEqual(draft.subject, "My receipt")

        message.riskBand = .scam
        host.rootView = reader(message)
        host.layoutSubtreeIfNeeded()
        renderer.openLink?(url)
        try await waitForReader("destination confirmation") { window.attachedSheet != nil }
        XCTAssertEqual(opened, [url])
        let sheet = try XCTUnwrap(window.attachedSheet)
        let content = try XCTUnwrap(sheet.contentView)
        let cancel = try XCTUnwrap(descendant(NSButton.self, in: content) { $0.title == "Cancel" })
        cancel.performClick(nil)
        try await waitForReader("cancelled confirmation") { window.attachedSheet == nil }
        XCTAssertEqual(opened, [url])
        renderer.openLink?(url)
        try await waitForReader("second destination confirmation") { window.attachedSheet != nil }
        let second = try XCTUnwrap(window.attachedSheet?.contentView)
        let open = try XCTUnwrap(descendant(NSButton.self, in: second) { $0.title == "Open" })
        open.performClick(nil)
        try await waitForReader("confirmed external URL") { opened.count == 2 }
        XCTAssertEqual(opened, [url, url])
    }

    // Each synthetic message has at most one button between the picker and its web view.
    // SwiftUI draws this button inside the hosting view, so exercise it with a real mouse event.
    private func controlAboveBody(in host: NSView) -> NSPoint? {
        host.layoutSubtreeIfNeeded()
        guard let picker = descendant(NSSegmentedControl.self, in: host),
              let web = descendant(WKWebView.self, in: host) else { return nil }
        let pickerFrame = picker.convert(picker.bounds, to: nil), webFrame = web.convert(web.bounds, to: nil)
        guard pickerFrame.minY - webFrame.maxY > 24 else { return nil }
        return NSPoint(x: pickerFrame.minX + 40, y: (pickerFrame.minY + webFrame.maxY) / 2)
    }

    private func clickControlAboveBody(in host: NSView, window: NSWindow) throws {
        let point = try XCTUnwrap(controlAboveBody(in: host))
        try click(at: point, in: window)
    }

    private func click(at point: NSPoint, in window: NSWindow) throws {
        window.makeKey()
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        let up = try event(.leftMouseUp)
        NSApp.postEvent(up, atStart: true)
        window.sendEvent(try event(.leftMouseDown))
        if NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil {
            window.sendEvent(up)
        }
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView,
                                       matching: (T) -> Bool = { _ in true }) -> T? {
        if let item = view as? T, matching(item) { return item }
        for child in view.subviews {
            if let item = descendant(type, in: child, matching: matching) { return item }
        }
        return nil
    }

    private func waitForReader(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for " + description)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testAnnoyanceListFromAMessageAndFromTheSidebar() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        try await client.perform(.start)
        let desk = Desk(client: client)
        desk.location = .mail(.annoyance)
        XCTAssertEqual(desk.locationTitle, "Annoyance List")
        try await client.perform(.addAnnoyanceRule(.domain, "catalog.example"))
        try await renderInBothAppearances(
            AnnoyanceListEditor(sender: "orders@another.example")
                .environmentObject(client).environmentObject(desk)
                .frame(width: 470, height: 340).background(Color(nsColor: .windowBackgroundColor)),
            width: 470, height: 340, name: "Annoyance List from a message")
        try await render(
            AnnoyanceListEditor(sender: nil).environmentObject(client).environmentObject(desk)
                .frame(width: 470, height: 340).background(Color(nsColor: .windowBackgroundColor)),
            width: 470, height: 340, name: "Manage Annoyance List", appearance: .darkAqua)

        var mail = MessageItem()
        mail.sender = "The Catalog"
        mail.senderAddress = "hello@catalog.example"
        mail.subject = "Weekend offers"
        mail.body = "Browse the new collection."
        mail.isAnnoyanceHeld = true
        mail.isAnnoyanceListed = true
        try await renderInBothAppearances(
            Reader(message: mail).environmentObject(client).environmentObject(desk),
            width: 540, height: 580, name: "Held message")
        XCTAssertEqual(client.state.annoyanceRules.map(\.value), ["catalog.example"])
        try await client.perform(.removeAnnoyanceRule(try XCTUnwrap(client.state.annoyanceRules.first).id))
        XCTAssertTrue(client.state.annoyanceRules.isEmpty)
    }

    func testUnsubscribeInReaderAndAnnoyanceList() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        var mail = MessageItem()
        mail.accountID = "synthetic-account"
        mail.sender = "Studio Dispatch <editor@news.studio.example>"
        mail.subject = "Studio Dispatch"
        mail.body = "This week at the studio."
        mail.unsubscribeAvailable = true
        mail.unsubscribeListID = "dispatch.studio.example"
        try await renderInBothAppearances(
            Reader(message: mail).environmentObject(client).environmentObject(desk),
            width: 540, height: 580, name: "Newsletter unsubscribe")

        let rule = try UnsubscribeJob.companyRule(from: mail.sender)
        var job = UnsubscribeJob(accountID: mail.accountID, messageID: mail.id, sender: mail.sender,
                                 rule: rule, listID: mail.unsubscribeListID)
        job.phase = .requested
        job.detail = "Waiting for confirmation from the publisher."
        client.state.unsubscribeJobs = [job]
        XCTAssertEqual(job.statusTitle, "Unsubscribe requested")
        var later = mail
        later.id = "next-issue"
        XCTAssertTrue(job.matches(later))
        later.accountID = "another-account"
        XCTAssertFalse(job.matches(later))
        later.accountID = mail.accountID
        later.sender = "editor@other.example"
        XCTAssertFalse(job.matches(later))

        try await renderInBothAppearances(
            AnnoyanceListEditor(sender: nil).environmentObject(client),
            width: 470, height: 410, name: "Unsubscribe requests")
        job.phase = .failed
        XCTAssertFalse(job.hasBrowserHandoff)
        job.handoffURL = URL(string: "https://studio.example/preferences")
        job.detail = UnsubscribeBrowserReadiness.browserMissing.message
        client.state.unsubscribeJobs = [job]
        XCTAssertTrue(job.hasBrowserHandoff)
        try await render(
            AnnoyanceListEditor(sender: nil).environmentObject(client),
            width: 470, height: 410, name: "Website unsubscribe recovery")
        job.phase = .needsUser
        XCTAssertTrue(job.hasBrowserHandoff)
        job.phase = .confirmed
        XCTAssertFalse(job.hasBrowserHandoff)
        XCTAssertEqual(job.statusTitle, "Unsubscribed")
        job.confirmedAllMarketing = true
        XCTAssertEqual(job.statusTitle, "Unsubscribed from all marketing")
        XCTAssertEqual(try UnsubscribeJob.companyRule(from: "news@co.uk").kind, .sender)
        XCTAssertEqual(try UnsubscribeJob.companyRule(from: "news@github.io").kind, .sender)
        XCTAssertEqual(try UnsubscribeJob.companyRule(from: "news@xn--55qx5d.cn").kind, .sender)
        XCTAssertEqual(try UnsubscribeJob.companyRule(from: "news@company.co.uk").kind, .domain)
    }

    func testSyncFooterKeepsBackgroundActivityQuietAndPrioritizesIssues() {
        var state = ClientState()
        state.busy = true
        state.syncProgress = "Updating folders · Personal"
        state.status = "Inboxes checked · importing older mail"
        let background = MailSyncIndicator(state: state, manualCheckVisible: false)
        XCTAssertEqual(background, .idle)
        XCTAssertEqual(background.title, "Mail Sync")

        let manual = MailSyncIndicator(state: state, manualCheckVisible: true)
        XCTAssertEqual(manual, .checking)
        XCTAssertEqual(manual.title, "Checking mail…")

        state.accountSync["personal"] = AccountSyncStatus(issue: "The mailbox is offline.")
        XCTAssertEqual(MailSyncIndicator(state: state, manualCheckVisible: true), .issue)
        state.accountSync.removeAll()
        state.syncFailure = "Could not read the local mail index."
        XCTAssertEqual(MailSyncIndicator(state: state, manualCheckVisible: false), .issue)
        XCTAssertEqual(MailSyncIndicator(state: state, manualCheckVisible: true), .issue)
    }

    func testGetMailDelaysFeedbackAndPreservesTheLoadedPage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        try await client.perform(.start)
        var account = AccountSettings()
        account.name = "Synthetic inbox"
        account.address = "reader@example.invalid"
        try await client.storeAccount(account)
        let desk = Desk(client: client)
        await desk.refreshList()
        await desk.refreshList(more: true)
        XCTAssertEqual(client.limit, 200)

        // Get Mail joins an existing check. Control its completion independently of disk and network speed.
        client.syncTask = Task {}
        var showedFeedback = false
        let observation = desk.objectWillChange.sink {
            if desk.manualCheckVisible { showedFeedback = true }
        }
        defer { observation.cancel() }
        await desk.sync()
        XCTAssertFalse(showedFeedback)
        XCTAssertFalse(desk.syncing)
        XCTAssertEqual(client.limit, 200)

        let gate = AsyncStream<Void>.makeStream()
        client.syncTask = Task { for await _ in gate.stream {} }
        let started = ContinuousClock.now
        let check = Task { await desk.sync() }
        let deadline = started + .seconds(5)
        while !desk.manualCheckVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(desk.syncing)
        XCTAssertTrue(desk.manualCheckVisible)
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .milliseconds(600))
        gate.continuation.finish()
        await check.value
        XCTAssertFalse(desk.syncing)
        XCTAssertFalse(desk.manualCheckVisible)
        XCTAssertEqual(client.limit, 200)
    }

    func testCompactFooterAndSyncDetailsDuringBackgroundImport() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        client.environment.schedulesBackgroundWork = false
        var account = AccountSettings()
        account.name = "Personal"
        client.state.accounts = [AccountMailbox(settings: account)]
        client.state.busy = true
        client.state.syncProgress = "Updating Personal · Archive"
        client.state.accountSync[account.id] = AccountSyncStatus(
            lastInboxCheck: Date(timeIntervalSince1970: 1_798_000_000), remainingInboxHeaders: 142)
        let view = VStack(alignment: .leading, spacing: 0) {
            MailSyncFooter(client: client, manualCheckVisible: false).frame(width: 170)
            Divider()
            MailSyncDetails(client: client)
        }
        .frame(width: 320, height: 200)
        .background(Color(nsColor: .windowBackgroundColor))
        try await renderInBothAppearances(view, width: 320, height: 200,
            name: "Compact sync footer and import details")
    }

    func testSyncDetailsShowLastSuccessfulCheckEvenAfterAnAccountError() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        var first = AccountSettings()
        first.name = "Personal"
        var second = AccountSettings()
        second.name = "Work"
        var third = AccountSettings()
        third.name = "Reading"
        client.state.accounts = [first, second, third].map { AccountMailbox(settings: $0) }
        let earlier = Date(timeIntervalSince1970: 1_798_000_000)
        let retried = AccountSyncStatus(lastInboxCheck: earlier, issue: "The mailbox is offline.", remainingInboxHeaders: 142)
        let firstError = AccountSyncStatus(issue: "Apple Mail needs permission.")
        client.state.accountSync = [first.id: retried, second.id: firstError]
        client.state.syncProgress = "Checking Reading…"
        XCTAssertEqual(retried.inboxCheckSummary, "Inbox checked " + earlier.formatted(date: .abbreviated, time: .shortened))
        XCTAssertEqual(firstError.inboxCheckSummary, "No successful inbox check yet")
        XCTAssertEqual(AccountSyncStatus().inboxCheckSummary, "Waiting for first inbox check")
        XCTAssertEqual(retried.headerImportSummary, "142 headers left to import")
        XCTAssertEqual(AccountSyncStatus(remainingInboxHeaders: 1).headerImportSummary, "1 header left to import")
        XCTAssertNil(AccountSyncStatus(remainingInboxHeaders: 0).headerImportSummary)
        XCTAssertNil(firstError.headerImportSummary)
        try await render(MailSyncDetails(client: client), width: 320, height: 360, name: "Account sync status")
    }

    func testNativeOnboardingSettingsAndReaderRender() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DaymailScreens-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        try await client.perform(.start)
        let desk = Desk(client: client)
        desk.starting = false
        let workspace = Workspace().environmentObject(client).environmentObject(desk)
        try await render(workspace, width: 1160, height: 720, name: "Onboarding")
        try await render(WelcomeGuide().environmentObject(client), width: 560, height: 480, name: "Welcome to Daymail")
        client.environment.unsubscribeBrowser = WelcomeBrowserFixture(result: .browserMissing)
        client.environment.codexStatus = { .unavailable }
        try await render(WelcomeGuide(initialStep: .checks).environmentObject(client),
                         width: 560, height: 480, name: "Welcome setup checks")
        try await render(Preferences().environmentObject(client).environmentObject(desk), width: 580, height: 565, name: "Settings")

        var message = MessageItem()
        message.sender = "Casey Example"
        message.senderAddress = "casey@example.org"
        message.recipients = "reader@example.net"
        message.subject = "Can you review the attached estimate?"
        message.body = "The estimate is ready for review. Please send your comments by Thursday."
        message.needsAttention = true
        message.analysisSource = "Local"
        message.explanation = "The sender requests your feedback by Thursday."
        try await render(Reader(message: message).environmentObject(client).environmentObject(desk),
                         width: 580, height: 680, name: "Message reader")

        var account = AccountSettings()
        account.address = "reader@example.net"
        account.name = "Personal"
        account.appleMailAccountID = "synthetic-mail-account"
        client.state.accounts = [AccountMailbox(settings: account, folders: ["INBOX", "Reading"])]
        try await render(AccountEditor(settings: account).environmentObject(client),
                         width: 510, height: 620, name: "Apple Mail account settings")
        var rule = FilingRule()
        rule.accountID = account.id
        rule.sender = "digest@example.org"
        rule.exactSubject = "Weekly reading list"
        rule.destination = "Reading"
        try await render(RuleEditor(rule: rule).environmentObject(client),
                         width: 490, height: 440, name: "Exact filing rule")
    }

    func testWelcomeCopiesLocalRepairPromptAndRechecksFixedSetup() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        client.environment.unsubscribeBrowser = WelcomeBrowserFixture(result: .browserMissing)
        client.environment.codexStatus = { .authentication }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let session = UnsubscribeSetupSession()
        await session.check(using: client)
        XCTAssertEqual(session.browser, .browserMissing)
        XCTAssertFalse(session.checking)
        session.copyRepairPrompt(to: pasteboard)
        XCTAssertTrue(session.copied)
        let prompt = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(prompt.contains(try XCTUnwrap(UnsubscribeBrowserReadiness.browserMissing.repairPrompt)))
        XCTAssertTrue(prompt.contains(CodexCLIStatus.authentication.message))
        client.environment.unsubscribeBrowser = WelcomeBrowserFixture(result: .ready)
        client.environment.codexStatus = { .ready }
        await session.check(using: client)
        XCTAssertEqual(client.state.codexReady, true)
        XCTAssertEqual(session.browser, .ready)
        XCTAssertFalse(session.copied)
        XCTAssertNil(session.repairPrompt)
    }

    func testWelcomePickerDiscoversAnAppleMailAccountAndGuideShowsItsConnection() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = MailClient(directory: directory)
        client.environment.schedulesBackgroundWork = false
        client.environment.appleMailAccounts = {
            [AppleMailAccount(id: "fixture", name: "Synthetic inbox", addresses: ["inbox@example.invalid"])]
        }
        try await client.perform(.start)
        let rect = NSRect(x: 0, y: 0, width: 580, height: 620)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: AppleMailAccountPicker().environmentObject(client)
            .frame(width: rect.width, height: rect.height))
        window.makeKeyAndOrderFront(nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while client.state.appleMailAccounts.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let choice = try XCTUnwrap(client.state.appleMailAccounts.first)
        try await client.perform(.connectAppleMailAccount(id: choice.id, address: try XCTUnwrap(choice.addresses.first)))
        XCTAssertEqual(client.state.accounts.map(\.settings.appleMailAccountID), ["fixture"])
        try await render(WelcomeGuide().environmentObject(client), width: 560, height: 480,
                         name: "Welcome with a connected mailbox")
        XCTAssertTrue(client.state.shouldShowWelcome)
    }

    func testReplyAllUsesReplyToAndExcludesOwnAddresses() throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        var account = AccountSettings()
        account.address = "reader@example.net"
        account.signature = "Reader"
        client.state.accounts = [AccountMailbox(settings: account)]
        let desk = Desk(client: client)
        var message = MessageItem()
        message.accountID = account.id
        message.senderAddress = "sender@example.org"
        message.replyTo = "team@example.org"
        message.recipients = "reader@example.net, team@example.org, casey@example.net"
        message.cc = "CASEY@example.net"
        message.subject = "Release"
        message.body = "Review please."
        desk.reply(to: message, mode: .replyAll)
        guard case let .compose(draft) = desk.sheet else { return XCTFail("Reply All should open a draft") }
        XCTAssertEqual(draft.accountID, account.id)
        XCTAssertEqual(draft.to, "team@example.org")
        XCTAssertEqual(draft.cc, "casey@example.net")
        XCTAssertEqual(draft.subject, "Re: Release")
        XCTAssertEqual(draft.inReplyToID, message.id)
        XCTAssertTrue(draft.body.isEmpty)
        XCTAssertEqual(draft.signature, "Reader")
        XCTAssertEqual(draft.originalMessage?.body, "Review please.")
        XCTAssertTrue(draft.outgoingText.contains("> Review please."))

        message.isConversationSent = true
        message.senderAddress = account.address
        message.replyTo = account.address
        message.recipients = "team@example.org, casey@example.net"
        message.cc = "review@example.org, CASEY@example.net"
        desk.reply(to: message, mode: .replyAll)
        guard case let .compose(sentReply) = desk.sheet else { return XCTFail("Expected a reply to the sent message") }
        XCTAssertEqual(sentReply.to, message.recipients)
        XCTAssertEqual(sentReply.cc, "review@example.org")
        XCTAssertEqual(sentReply.inReplyToID, message.id)
    }

    func testRiskFiltersAndCollapsedWarningsRenderInBothAppearances() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        func message(_ subject: String, from sender: String, address: String, band: TriageBand?,
                     read: Bool = false, text: String, evidence: String = "") -> MessageItem {
            var item = MessageItem()
            item.sender = sender
            item.senderAddress = address
            item.subject = subject
            item.isRead = read
            item.body = text
            item.snippet = text
            item.riskBand = band
            item.analysisSource = band == nil ? "" : "local"
            item.explanation = evidence
            item.requiresReview = item.hasRiskWarning
            return item
        }
        let pending = message("Thursday's agenda", from: "Morgan Lee", address: "morgan@example.org",
                              band: nil, text: "I added the draft agenda for our next meeting.")
        let safe = message("Thanks for meeting", from: "Jules Fischer", address: "jules@example.org",
                           band: .safe, read: true, text: "The updated minutes are ready for review.")
        let suspicious = message("Parcel update", from: "Regional Parcel Customer Service",
                                 address: "delivery-notifications@independent-sender.example", band: .suspicious,
                                 text: "We have an update about your shipment.",
                                 evidence: "The sending domain does not match the delivery service.")
        let scam = message("Reschedule your delivery", from: "Delivery Desk", address: "dispatch@notification-center.account-services.unrelated.example",
                           band: .scam, read: true, text: "We could not deliver your package. Use the link in this message to arrange another delivery.",
                           evidence: "The sender claims to be the carrier. Its unrelated sending domain and shortened redelivery link indicate impersonation.")
        let messages = [scam, suspicious, safe, pending]
        XCTAssertEqual(messages.map(\.riskLabel), ["Obvious scam", "Suspicious", "Looks safe", "Awaiting analysis"])
        XCTAssertEqual(messages.map(\.hasRiskWarning), [true, true, false, false])
        XCTAssertEqual(Destination.riskFilters.map(\.title), ["All Mail", "Safe", "Suspicious", "Obvious Scam"])
        XCTAssertEqual(Destination.riskFilters.compactMap(\.riskBand), [.safe, .suspicious, .scam])
        var spam = suspicious
        spam.risk = "spam"
        XCTAssertEqual(spam.riskLabel, "Suspected spam")
        var unknown = pending
        unknown.requiresReview = true
        XCTAssertEqual(unknown.riskLabel, "Needs review")
        let startOfDay = Calendar.current.startOfDay(for: Date())
        client.state.messages = messages.enumerated().map { index, value in
            var message = value
            message.date = startOfDay.addingTimeInterval(index < 2 ? Double(3600 - index * 60) : Double(-index * 60))
            return message
        }
        desk.location = .mail(.inbox)
        let preview = HStack(spacing: 0) {
            VStack(spacing: 0) {
                MailListControls()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
                MessageList(selection: .constant(scam.id), scope: .inbox)
            }.frame(width: 250).background(.background)
            Divider()
            Reader(message: scam)
        }.environmentObject(client).environmentObject(desk)
        try await render(preview, width: 820, height: 540, name: "Triage light", appearance: .aqua)
        try await render(preview, width: 820, height: 540, name: "Triage dark", appearance: .darkAqua)
    }

    func testLastMessagePreviewBeforeNextDay() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        let today = Calendar.current.startOfDay(for: .now)
        var first = MessageItem()
        first.sender = "Harbor Books"
        first.subject = "Your reservation is ready"
        first.snippet = "You can pick up your book this week."
        first.date = today.addingTimeInterval(3600)
        first.riskBand = .safe
        var last = MessageItem()
        last.sender = "Studio Notes"
        last.subject = "New workshop dates, speaker introductions and the full program for next month"
        last.date = today
        last.riskBand = .safe
        var previous = MessageItem()
        previous.sender = "Delivery Desk"
        previous.senderAddress = "hello@notification-center.account-services.unrelated.example"
        previous.subject = "Parcel update"
        previous.conversationCount = 52
        previous.date = today.addingTimeInterval(-3600)
        previous.riskBand = .suspicious
        for width in [475, 270] {
            client.state.messages = [first, last, previous]
            let list = MessageList(selection: .constant(first.id), scope: .inbox)
                .environmentObject(client).environmentObject(desk)
            let host = NSHostingView(rootView: list)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 440),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: width == 475 ? .darkAqua : .aqua)
            window.contentView = host
            window.orderFront(nil)
            try await waitForReader("the two days of mail") {
                self.descendant(NSTableView.self, in: host)?.numberOfRows == 5
            }
            let table = try XCTUnwrap(descendant(NSTableView.self, in: host))
            // Today, two messages, Yesterday, one warning. A header can arrive before its body.
            host.layoutSubtreeIfNeeded()
            let previewHeight = table.rect(ofRow: 1).height
            let nextDayOrigin = table.rect(ofRow: 3).minY
            XCTAssertEqual(table.rect(ofRow: 2).height, previewHeight, accuracy: 1)
            client.state.messages[1].snippet = "View the schedule and choose your favorite sessions before registration opens."
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(table.rect(ofRow: 2).height, previewHeight, accuracy: 1)
            XCTAssertEqual(table.rect(ofRow: 3).minY, nextDayOrigin, accuracy: 1)
            try exportScreenshot(of: host, rect: host.bounds, name: "Rows \(width) preview", doubleResolution: false)

            // A warning must still grow to fit a wrapped sender domain.
            client.state.messages[1].riskBand = .suspicious
            client.state.messages[1].senderAddress = previous.senderAddress
            try await waitForReader("the complete sender domain") {
                host.layoutSubtreeIfNeeded()
                return table.rect(ofRow: 2).height == table.rect(ofRow: 4).height
            }
            if width == 270 { XCTAssertGreaterThan(table.rect(ofRow: 2).height, previewHeight) }
        }
    }

    func testSmartTagIconsInMessageRows() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        func message(_ subject: String, from sender: String, tags: [MailSmartTag]) -> MessageItem {
            var message = MessageItem()
            message.subject = subject
            message.sender = sender
            message.risk = "ordinary"
            message.riskBand = .safe
            message.analysisSource = "local"
            message.smartTags = tags
            return message
        }

        let digest = message("This week’s orders and deliveries", from: "The Shop Digest",
                             tags: [.delivery, .newsletter, .shopping, .important, .newsletter])
        XCTAssertEqual(digest.displayedSmartTags, [.newsletter, .important, .shopping, .delivery])
        XCTAssertEqual(digest.displayedSmartTags.map(\.symbol), ["newspaper", "star", "bag", "shippingbox"])
        for tag in digest.displayedSmartTags {
            XCTAssertNotNil(NSImage(systemSymbolName: tag.symbol, accessibilityDescription: tag.title), tag.title)
        }

        var delivery = message("Your order is on its way", from: "Harbor Books", tags: [.shopping, .delivery])
        delivery.riskBand = nil
        delivery.requiresReview = true
        XCTAssertEqual(delivery.displayedSmartTags, [.shopping, .delivery])

        let untagged = message("Minutes from Tuesday", from: "Casey", tags: [])
        XCTAssertTrue(untagged.displayedSmartTags.isEmpty)
        var warning = message("Update your payment details", from: "Billing", tags: [.important])
        for band in [TriageBand.suspicious, .scam] {
            warning.riskBand = band
            XCTAssertTrue(warning.displayedSmartTags.isEmpty)
        }
        var unverified = digest
        unverified.riskBand = nil
        for risk in ["", "unknown", "spam", "suspicious", "scam"] {
            unverified.risk = risk
            XCTAssertTrue(unverified.displayedSmartTags.isEmpty)
        }
        warning.risk = "scam"
        warning.senderAddress = "billing@unrelated.example"

        client.state.messages = [digest, delivery, untagged, warning]
        let preview = MessageList(selection: .constant(delivery.id), scope: .inbox)
            .environmentObject(client).environmentObject(desk)
        try await render(preview, width: 250, height: 375, name: "Smart Tag rows light", appearance: .aqua)
        try await render(preview, width: 250, height: 375, name: "Smart Tag rows dark", appearance: .darkAqua)
    }

    func testAccountFiltersAndShortcutsKeepTheirScope() {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        var account = AccountSettings()
        account.name = "Work"
        let personal = AccountSettings()
        client.state.accounts = [AccountMailbox(settings: personal), AccountMailbox(settings: account, folders: ["INBOX", "Projects"])]
        var oldSelection = MessageItem()
        oldSelection.accountID = personal.id
        client.state.selected = oldSelection
        desk.location = .mail(.accountInbox(accountID: account.id))
        desk.compose()
        guard case .compose(let draft) = desk.sheet else { return XCTFail("Expected a new draft") }
        XCTAssertEqual(draft.accountID, account.id)
        XCTAssertEqual(desk.sortOrder, .newest)
        desk.activeRisk = .suspicious
        desk.sortOrder = .oldest
        XCTAssertEqual(desk.location, .mail(.accountInbox(accountID: account.id)))
        XCTAssertEqual(desk.activeRisk, .suspicious)
        desk.location = .mail(.inbox)
        XCTAssertEqual(desk.activeRisk, .suspicious)
        XCTAssertEqual(desk.sortOrder, .oldest)
        desk.location = .mail(.scamMail)
        XCTAssertEqual(desk.activeRisk, .scam)
        desk.activeRisk = .safe
        XCTAssertEqual(desk.location, .mail(.safeMail))
        desk.activeRisk = nil
        XCTAssertEqual(desk.location, .mail(.all))
    }

    func testMessageSectionsRespectLocalMidnightAndImportantOrder() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 8)))
        func message(_ id: String, _ offset: Double, priority: Bool = false) -> MessageItem {
            var m = MessageItem()
            m.id = id
            m.date = midnight.addingTimeInterval(offset)
            m.isPriorityForList = priority
            return m
        }
        let latest = message("latest", 60)
        let earlier = message("earlier", 0)
        let yesterday = message("yesterday", -1, priority: true)
        func grouped(_ messages: [MessageItem], _ order: MailListSort) -> [[String]] {
            MessageListSection.groups(messages, sort: order, calendar: calendar).map { $0.messages.map(\.id) }
        }
        XCTAssertEqual(grouped([latest, earlier, yesterday], .newest), [["latest", "earlier"], ["yesterday"]])
        XCTAssertEqual(grouped([yesterday, earlier, latest], .oldest), [["yesterday"], ["earlier", "latest"]])
        XCTAssertEqual(grouped([yesterday, latest, earlier], .importantFirst), [["yesterday"], ["latest", "earlier"]])
        XCTAssertTrue(grouped([], .newest).isEmpty)
    }

    func testAccountContextRevisionLabelTracksTheMatchingAccount() {
        var account = AccountSettings()
        account.summaryBasePrompt = "Digital instructions marketplace"
        account.replyBasePrompt = "PDF upload support"
        var other = AccountSettings()
        other.summaryBasePrompt = "Unrelated project"
        var state = ClientState()
        state.analysisPromptVersion = "global-policy"
        state.accounts = [AccountMailbox(settings: other, folders: []), AccountMailbox(settings: account, folders: [])]
        var mail = MessageItem()
        mail.accountID = account.id
        mail.analysisRevision = account.analysisRevision
        XCTAssertTrue(mail.analysisVersionLabel(in: state).hasPrefix("Current · "))
        state.accounts[1].settings.replyBasePrompt = "Changed upload instructions"
        XCTAssertTrue(mail.analysisVersionLabel(in: state).contains("awaiting reanalysis"))
    }

    func testSmartTagsAndAnalysisVersionRenderInSettingsAndReader() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        let current = "triage-v1-" + String(repeating: "1234567890abcdef", count: 4)
        client.state.analysisPromptVersion = current
        client.state.archiveAnalysisStatus = "Checking older messages"
        let destinations = MailSmartTag.allCases.map { Destination.mail(.smartTag($0)) }
        XCTAssertEqual(Set(destinations.map(\.title)), ["Newsletter", "Important", "Shopping", "Delivery"])
        var mail = MessageItem()
        mail.risk = "ordinary"
        mail.riskBand = .safe
        mail.analysisSource = "local"
        mail.analysisRevision = current
        mail.importance = "normal"
        mail.smartTags = [.shopping, .delivery]
        XCTAssertEqual(mail.smartTagSummary, "Shopping, Delivery")
        XCTAssertEqual(mail.analysisVersionLabel(current: current), "Current · triage-v1-1234567890ab…")
        let assessment = MessageAssessment(message: mail, expanded: .constant(true), createRule: {})
        try await render(assessment.padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                         .environmentObject(client).environmentObject(desk),
                         width: 480, height: 235, name: "Smart tags and analysis revision", appearance: .aqua)
        try await render(Form { ArchiveAnalysisSettings() }.formStyle(.grouped).environmentObject(client),
                         width: 535, height: 165, name: "Archive analysis settings")
        XCTAssertTrue(mail.analysisVersionLabel(current: "updated").contains("awaiting reanalysis"))
        mail.analysisRevision = nil
        XCTAssertTrue(mail.analysisVersionLabel(current: current).contains("Legacy"))
        mail.analysisSource = ""
        XCTAssertEqual(mail.analysisVersionLabel(current: current), "Awaiting analysis")
        mail.archiveExcluded = true
        XCTAssertEqual(mail.analysisVersionLabel(current: current), "Outside automatic archive analysis")
        mail.archiveExcluded = false
        mail.riskBand = nil
        mail.requiresReview = true
        mail.smartTags = [.newsletter]
        XCTAssertEqual(mail.riskLabel, "Needs review")
        XCTAssertEqual(mail.smartTagSummary, "Newsletter")
        for risk in ["", "unknown", "spam", "suspicious", "scam"] {
            mail.risk = risk
            XCTAssertTrue(mail.smartTagSummary.isEmpty)
        }
    }

    private func renderInBothAppearances<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String) async throws {
        try await render(view, width: width, height: height, name: name, appearance: .aqua)
        try await render(view, width: width, height: height, name: "\(name) dark", appearance: .darkAqua)
    }

    private func render<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String,
                                 appearance: NSAppearance.Name? = nil, doubleResolution: Bool = false, captureWindow: Bool = false,
                                 ready: (() -> Bool)? = nil) async throws {
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = view.withFixtureContacts().frame(width: width, height: height)
        let host: NSView
        if captureWindow {
            let controller = NSHostingController(rootView: content)
            controller.sceneBridgingOptions = [.toolbars]
            window.contentViewController = controller
            window.setContentSize(rect.size)
            host = controller.view
        } else {
            host = NSHostingView(rootView: content)
            window.contentView = host
        }
        host.frame = rect
        if let ready {
            window.orderFront(nil)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !ready() && ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
            }
            guard ready() else { return XCTFail("The visible message bodies did not finish loading") }
        }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.displayIfNeeded()
        let surface = captureWindow ? (window.contentView?.superview ?? host) : host
        try exportScreenshot(of: surface, rect: surface.bounds, name: name, doubleResolution: doubleResolution)
        if captureWindow, let directory = ProcessInfo.processInfo.environment["DAYMAIL_TEST_ARTIFACTS"] {
            let ownWindows = try await SCShareableContent.currentProcess.windows
            let source = try XCTUnwrap(ownWindows.first { $0.windowID == CGWindowID(window.windowNumber) })
            let configuration = SCStreamConfiguration()
            configuration.width = Int(source.frame.width)
            configuration.height = Int(source.frame.height)
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: source),
                                                                    configuration: configuration)
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appending(path: name + ".png"), options: .atomic)
        }
    }

    private func exportScreenshot(of host: NSView, rect: NSRect, name: String, doubleResolution: Bool) throws {
        let bitmap: NSBitmapImageRep
        if doubleResolution || ProcessInfo.processInfo.environment["DAYMAIL_RETINA_FIXTURES"] == "1" {
            bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(rect.width * 2),
                pixelsHigh: Int(rect.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = rect.size
        } else {
            bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
        }
        host.cacheDisplay(in: rect, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 8_000, "The native view should render visible controls")
        if let location = ProcessInfo.processInfo.environment["DAYMAIL_TEST_ARTIFACTS"] {
            let folder = URL(fileURLWithPath: location, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension ScreenTests {
    /// A native product-page window, captured from this test process with an isolated fictional mailbox.
    func testProductPageWorkspaceHero() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = MailClient(directory: folder)
        client.environment.schedulesBackgroundWork = false
        client.environment.getPassword = { _ in throw MailTransportError.missingPassword }
        client.environment.codexStatus = { .unavailable }
        client.environment.makeTransport = { _ in throw MailTransportError.missingPassword }
        client.environment.appleMailAccounts = { [] }
        try await client.perform(.start)
        var studio = AccountSettings()
        studio.name = "Field Notes"
        studio.address = "rowan@fieldnotes.example"
        studio.sentFolder = "Sent"
        var personal = AccountSettings()
        personal.name = "Personal"
        personal.address = "rowan@post.example"
        try await client.storeAccount(studio)
        try await client.storeAccount(personal)
        let studioID = try XCTUnwrap(UUID(uuidString: studio.id))
        let personalID = try XCTUnwrap(UUID(uuidString: personal.id))
        let iris = ProfileParticipant(address: "iris@alderpress.example", displayName: "Iris Vale", detail: "Production editor at Alder Press")
        let today = Calendar.current.startOfDay(for: .now).addingTimeInterval(10 * 3600)
        var summaries: [String: String] = [:]
        func seed(_ uid: UInt32, _ subject: String, from sender: String, to recipient: String, account: UUID,
                  hoursAgo: Double, folder: String = "INBOX", references: [String] = [], text: String,
                  summary: String, tags: [SmartTag] = [], risky: Bool = false) async throws -> String {
            let message = RemoteMessage(uid: uid, subject: subject, sender: sender, to: [recipient],
                date: today.addingTimeInterval(-hoursAgo * 3600), messageID: "<hero-\(uid)@fieldnotes.example>",
                references: references, text: text)
            let id = try await client.cache(message, in: MailLocation(account, folder, 1, uid), body: true, historical: true)
            let assessment = Data(#"{"result":{"version":1,"risk":"ordinary","importance":"normal","actionNeeded":true,"category":"Work","explanation":"Routine correspondence.","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
            let warning = Data(#"{"result":{"version":1,"risk":"suspicious","importance":"normal","actionNeeded":false,"category":"Delivery","explanation":"The sender domain differs from the claimed delivery service.","reviewReasons":[],"source":"local","processingComplete":true}}"#.utf8)
            try await client.repository.analyze(id, result: risky ? warning : assessment, attention: !tags.isEmpty,
                review: risky, riskBand: risky ? .suspicious : .safe, smartTags: tags)
            summaries[id] = summary
            return id
        }
        let fromIris = "Iris Vale <\(iris.address)>"
        _ = try await seed(1, "Cover stock", from: fromIris, to: studio.address, account: studioID, hoursAgo: 12,
            text: "Let’s use the uncoated moss-green cover. The grain looks lovely on the field guide.",
            summary: "Iris chose uncoated moss-green stock for the field guide cover.")
        _ = try await seed(2, "Proof delivery", from: fromIris, to: studio.address, account: studioID, hoursAgo: 24,
            text: "Could you send all six proof pages as one PDF? I’d like to check the spreads in order.",
            summary: "Iris asked for one six-page PDF to check the spreads in order.")
        _ = try await seed(3, "The field guide proof", from: "Rowan Bell <\(studio.address)>", to: iris.address,
            account: studioID, hoursAgo: 19, folder: "Sent", text: "The six-page PDF is ready. Could you check the cover before the press run?",
            summary: "Rowan sent the proof and asked Iris to check the cover.")
        _ = try await seed(4, "Your paper samples are on their way", from: "Folio Supply <orders@folio.example>",
            to: studio.address, account: studioID, hoursAgo: 3, text: "The seed paper and linen swatches have left the bindery.",
            summary: "Folio shipped the sample pack.", tags: [.delivery])
        _ = try await seed(5, "Sketch walk along the river", from: "Alex Rivera <alex@sketchclub.example>",
            to: personal.address, account: personalID, hoursAgo: 2, text: "Meet by the stone bridge and bring your sketchbook.",
            summary: "The sketch group meets at the stone bridge.")
        _ = try await seed(6, "A few things worth printing", from: "The Margin <letters@margin.example>",
            to: studio.address, account: studioID, hoursAgo: 1.5, text: "This week’s letter visits a little letterpress workshop by the sea.",
            summary: "The Margin visits a coastal letterpress studio.", tags: [.newsletter])
        _ = try await seed(7, "Parcel on hold", from: "Parcel Desk <service@parcel-update.example>",
            to: personal.address, account: personalID, hoursAgo: 1, text: "The delivery notice asks for a redelivery fee.",
            summary: "The delivery notice uses an unrelated sending domain.", risky: true)
        let selected = try await seed(8, "Re: The field guide proof", from: fromIris, to: studio.address,
            account: studioID, hoursAgo: 0, references: ["<hero-3@fieldnotes.example>"],
            text: "The moss-green cover looks beautiful, Rowan. The uncoated stock was a good choice, and all six pages are in the right order.\n\nShall I reserve Friday’s press slot?\n\nIris",
            summary: "Iris approved the cover and all six pages. She asks whether to book Friday’s press slot.", tags: [.important])
        for job in try await client.repository.profileIndexBatch(limit: 20) {
            let people = job.message.location.account == studioID && [1, 2, 3, 8].contains(job.message.location.uid) ? [iris] : []
            _ = try await client.repository.finishProfileIndex(job, participants: people)
        }
        while let job = try await client.repository.nextProfileSummary(now: .now, cachedOnly: true) {
            let saved = try await client.repository.finishProfileSummary(job, summary: try XCTUnwrap(summaries[job.message.id]))
            XCTAssertTrue(saved)
        }
        for _ in 0..<(summaries.count * 2) {
            guard let job = try await client.repository.nextMailSummary(now: .now, cachedOnly: true, includeHistorical: true) else { break }
            let text: String
            switch job {
            case .message(let turn): text = try XCTUnwrap(summaries[turn.message.id])
            case .conversation(let thread): text = thread.singleMessageSummary ?? "Iris approved the six-page proof and can reserve Friday’s press slot."
            }
            let saved = try await client.repository.finishMailSummary(job, summary: text)
            XCTAssertTrue(saved)
        }
        let desk = Desk(client: client)
        desk.starting = false
        desk.location = .mail(.inbox)
        await desk.refreshList()
        let suite = "Daymail.ProductHero." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(true, forKey: "sidebar.smartTags")
        let ui = Workspace().environmentObject(client).environmentObject(desk).defaultAppStorage(preferences)
            .environment(\.phonebookLookup, { address, _ in
                address == "iris@alderpress.example" ? .match(PhonebookContact(name: "Iris Vale", jobTitle: "Production editor", organization: "Alder Press")) : .noMatch
            }).environment(\.colorScheme, .dark)
        let controller = NSHostingController(rootView: ui)
        controller.sceneBridgingOptions = [.toolbars]
        let window = NSWindow(contentViewController: controller)
        window.styleMask.formUnion([.titled, .closable, .miniaturizable, .resizable])
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 1380, height: 750))
        if let screen = NSScreen.screens.max(by: { $0.backingScaleFactor < $1.backingScaleFactor }) {
            window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - window.frame.width / 2,
                                          y: screen.visibleFrame.midY - window.frame.height / 2))
        }
        window.makeKeyAndOrderFront(nil)
        let host = controller.view
        func listTable() -> NSTableView? {
            descendant(NSTableView.self, in: host) { $0.bounds.width > 255 && $0.numberOfRows >= 6 }
        }
        try await waitForReader("the populated synthetic inbox") { listTable() != nil && client.state.messages.first?.id == selected }
        let list = try XCTUnwrap(listTable())
        list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try await waitForReader("the open proof and its prepared recaps") {
            client.state.selected?.id == selected && client.state.threadSummaryProgress?.phase == .complete
        }
        guard let directory = ProcessInfo.processInfo.environment["DAYMAIL_TEST_ARTIFACTS"] else { return }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        host.displayIfNeeded()
        let ownWindows = try await SCShareableContent.currentProcess.windows
        let source = try XCTUnwrap(ownWindows.first { $0.windowID == CGWindowID(window.windowNumber) })
        let filter = SCContentFilter(desktopIndependentWindow: source)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(source.frame.width * CGFloat(filter.pointPixelScale))
        configuration.height = Int(source.frame.height * CGFloat(filter.pointPixelScale))
        configuration.captureResolution = .best
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 100_000)
        let name = "Daymail product window composite dark"
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try png.write(to: output.appending(path: name + ".png"), options: .atomic)
    }
}
