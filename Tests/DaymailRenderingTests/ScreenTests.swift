import AppKit
@testable import DaymailBridge
@testable import MailIntelligence
import MailStore
import MailTransportKit
import SwiftUI
import WebKit
import XCTest

private struct SyntheticReplyProvider: LocalInference, CodexAnalysis {
    func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
        #"{"excerpts":["Please review the invoice tomorrow."],"question":""}"#
    }

    func respond(to request: SanitizedCodexRequest, beforeDispatch: @Sendable () async throws -> Void) async throws -> String {
        try await beforeDispatch()
        return #"{"text":"I can review the invoice tomorrow.","references":[1],"uncertain":false}"#
    }
}

@MainActor
final class ScreenTests: XCTestCase {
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
            message.id = "synthetic-\(number)"
            message.subject = "Project schedule"
            message.isConversationSent = number.isMultiple(of: 2)
            message.sender = message.isConversationSent ? "Jordan Lee" : "Alex Chen"
            message.senderAddress = message.isConversationSent ? "jordan@example.org" : "alex@example.net"
            message.recipients = message.isConversationSent ? "alex@example.net" : "jordan@example.org"
            message.folder = message.isConversationSent ? "Sent" : "INBOX"
            message.body = note
            message.date = Date(timeIntervalSince1970: Double(1_700_000_000 + 900 * number))
            return message
        }
        var anchor = items[0]
        anchor.body = ""
        anchor.bodyLoadError = "This body is currently unavailable."
        client.state.selected = anchor
        var loaded = Set<String>()
        let reader = ConversationReader(anchor: anchor, messages: items) { id in
            loaded.insert(id)
            return try XCTUnwrap(items.first { $0.id == id })
        }.environmentObject(client).environmentObject(desk)
        let healthy = ConversationReader(anchor: items[2], messages: items) { id in
            try XCTUnwrap(items.first { $0.id == id })
        }.environmentObject(client).environmentObject(desk)
        try await render(healthy, width: 720, height: 540, name: "Numbered conversation map", appearance: .aqua)
        try await render(healthy, width: 365, height: 540, name: "Compact conversation map", appearance: .darkAqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: reader)
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()

        func timeline(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > 300 { return scroll }
            return view.subviews.lazy.compactMap { timeline(in: $0) }.first
        }
        func waitUntil(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            repeat {
                host.layoutSubtreeIfNeeded()
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            return false
        }
        let visible = try await waitUntil { timeline(in: host) != nil }
        XCTAssertTrue(visible)
        XCTAssertFalse(loaded.contains(anchor.id), "An unavailable anchor waits for explicit Retry.")
        window.makeKey()
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .option], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "6", charactersIgnoringModifiers: "6", isARepeat: false, keyCode: 22))
        XCTAssertTrue(window.performKeyEquivalent(with: key), "The sixth map button should receive its shortcut.")
        func reachedLastCard() -> Bool {
            guard loaded.contains(items[5].id), let scroll = timeline(in: host), let document = scroll.documentView else { return false }
            return abs(document.bounds.maxY - scroll.documentVisibleRect.maxY) < 3
        }
        let jumped = try await waitUntil(reachedLastCard)
        XCTAssertTrue(jumped, "The short last card should align with the top of the viewport.")
        XCTAssertEqual(client.state.selected?.id, anchor.id)
        window.setContentSize(NSSize(width: 365, height: 480))
        let stayedAtLast = try await waitUntil(reachedLastCard)
        XCTAssertTrue(stayedAtLast)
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
            var draft = ComposeDraft()
            draft.inReplyToID = "synthetic-parent"
            draft.body = "My own words."
            let editor = ComposeEditor(draft: draft)
            let started = expectation(description: "Provider started")
            let ended = expectation(description: "Composer released the pending reply")
            let observe = editor.$failure.compactMap { $0 }.sink { _ in ended.fulfill() }
            var suspended: CheckedContinuation<ReplySuggestion, Never>?
            let task = try XCTUnwrap(editor.requestReply("Please shorten it.",
                timeout: stopManually ? .seconds(120) : .milliseconds(50)) { _ in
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
        window.contentView = NSHostingView(rootView: SheetHost(desk: desk).environmentObject(client))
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
            Composer(editor: editor).environmentObject(client)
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

    func testReaderUsesFormattedSafeMailAndResetsForTheNextMessage() async throws {
        let client = MailClient(directory: FileManager.default.temporaryDirectory)
        let desk = Desk(client: client)
        var message = MessageItem()
        message.riskBand = .safe
        message.subject = "A short note"
        message.htmlBody = "<p>A short formatted message.</p>"
        message.body = "Plain alternative."
        func reader(_ message: MessageItem) -> some View {
            Reader(message: message).environmentObject(client).environmentObject(desk)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: reader(message))
        window.contentView = host
        func webView(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap { webView(in: $0) }.first
        }
        func waitForBody(_ matches: (WKWebView?) -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                host.layoutSubtreeIfNeeded()
                if matches(webView(in: host)) { return true }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            return false
        }
        let openedShortMessage = try await waitForBody { web in
            guard let web else { return false }
            return web.url != nil && !web.isLoading && web.frame.height > 0 && web.frame.height < 200
        }
        XCTAssertTrue(openedShortMessage, "A short Safe message should open in a compact HTML view.")
        message.id = UUID().uuidString
        message.riskBand = .suspicious
        host.rootView = reader(message)
        let openedPlainText = try await waitForBody { $0 == nil }
        XCTAssertTrue(openedPlainText, "Opening a warning should select its plain alternative.")
        message.riskBand = .safe
        host.rootView = reader(message)
        let safeRevision = try await waitForBody { $0?.isLoading == false }
        XCTAssertTrue(safeRevision)
        message.riskBand = .scam
        host.rootView = reader(message)
        let revisedWarning = try await waitForBody { $0 == nil }
        XCTAssertTrue(revisedWarning, "A new warning on the current message should return to plain text.")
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
        try await render(
            AnnoyanceListEditor(sender: "orders@another.example")
                .environmentObject(client).environmentObject(desk)
                .frame(width: 470, height: 340).background(Color(nsColor: .windowBackgroundColor)),
            width: 470, height: 340, name: "Annoyance List from a message", appearance: .aqua)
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
        try await render(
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
        try await render(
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

        try await render(
            AnnoyanceListEditor(sender: nil).environmentObject(client),
            width: 470, height: 410, name: "Unsubscribe requests")
        job.phase = .confirmed
        XCTAssertEqual(job.statusTitle, "Unsubscribed")
        job.confirmedAllMarketing = true
        XCTAssertEqual(job.statusTitle, "Unsubscribed from all marketing")
        XCTAssertEqual(try UnsubscribeJob.companyRule(from: "news@co.uk").kind, .sender)
        XCTAssertEqual(try UnsubscribeJob.companyRule(from: "news@github.io").kind, .sender)
        XCTAssertEqual(try UnsubscribeJob.companyRule(from: "news@xn--55qx5d.cn").kind, .sender)
        XCTAssertEqual(try UnsubscribeJob.companyRule(from: "news@company.co.uk").kind, .domain)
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

    private func render<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String,
                                 appearance: NSAppearance.Name? = nil) async throws {
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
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
