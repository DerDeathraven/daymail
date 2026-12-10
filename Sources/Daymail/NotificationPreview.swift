import AppKit
import DaymailBridge
import SwiftUI

/// A key panel can accept keyboard input while the app underneath keeps its Space.
private final class MailPreviewPanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { close() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func close() {
        super.close()
        contentView = nil
    }
}

@MainActor
struct MiniMailSource {
    let load: (String, String?) async throws -> MessageItem
    let refresh: (MessageItem) async throws -> MessageItem?
    let confirmLink: (String, String) async throws -> Bool

    static func local(_ client: MailClient) -> Self {
        Self(load: client.notificationPreview, refresh: client.refreshedNotificationPreview,
             confirmLink: client.notificationLinkNeedsConfirmation)
    }
}

@MainActor
final class MiniMailPanel {
    static let shared = MiniMailPanel()
    private lazy var panel: NSPanel = {
        let panel = MailPreviewPanelWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 430),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Daymail Preview"
        panel.identifier = NSUserInterfaceItemIdentifier("notification.preview")
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .canJoinAllApplications]
        panel.hidesOnDeactivate = false
        panel.isExcludedFromWindowsMenu = true
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 350, height: 240)
        return panel
    }()

    func show(id: String, accountID: String?, client: MailClient,
              composeInDaymail: ((ComposeDraft) -> Void)? = nil, seeInDaymail: @escaping (String) -> Void) {
        show(id: id, accountID: accountID, source: .local(client),
             composeInDaymail: composeInDaymail, seeInDaymail: seeInDaymail)
    }

    func show(id: String, accountID: String?, source: MiniMailSource,
              composeInDaymail: ((ComposeDraft) -> Void)? = nil, seeInDaymail: @escaping (String) -> Void) {
        let content = MiniMailReader(id: id, accountID: accountID, source: source, seeInDaymail: {
            self.dismiss()
            seeInDaymail(id)
        }, compose: { draft in
            self.dismiss()
            if let composeInDaymail { composeInDaymail(draft) } else { seeInDaymail(id) }
        })
        panel.contentView = NSHostingView(rootView: content)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            var size = panel.frame.size
            size.width = min(size.width, frame.width)
            size.height = min(size.height, frame.height)
            let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2)
            panel.setFrame(NSRect(origin: origin, size: size), display: false)
        }
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    var isVisible: Bool { panel.isVisible }
    func dismiss() { panel.close() }
}

enum NotificationSample {
    static let id = "daymail-test-notification"
    static let message: MessageItem = {
        var mail = MessageItem()
        mail.id = id
        mail.sender = "Daymail"
        mail.subject = "Test notification"
        mail.body = "Your mail notifications are working. New mail will open in this preview."
        mail.riskBand = .safe
        return mail
    }()
}

struct MiniMailReader: View {
    let id: String
    let accountID: String?
    let source: MiniMailSource
    let seeInDaymail: () -> Void
    let compose: (ComposeDraft) -> Void
    @State private var message: MessageItem?
    @State private var error: String?
    @State private var display = MessageDisplayState()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let message {
                    MailRiskIcon(message: message).accessibilityHidden(true)
                    Text(message.riskLabel).font(.subheadline.weight(.medium))
                }
                Spacer()
                Button("See in Daymail", systemImage: "arrow.up.forward.app", action: seeInDaymail)
                    .disabled(message == nil).accessibilityIdentifier("notification.seeInDaymail")
            }.padding(.horizontal, 18).padding(.vertical, 10)
            Divider()
            if let message {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: message.subject.isEmpty ? "(No subject)" : message.subject)
                            .font(.title3.weight(.semibold))
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: message.sender).font(.subheadline.weight(.medium))
                            Spacer(minLength: 8)
                            Text(message.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Divider()
                        if let issue = message.bodyLoadError {
                            Text(verbatim: issue).font(.caption).foregroundStyle(.secondary)
                        }
                        MessageBody(message: message, display: $display, compose: compose, checkSourceRisk: {
                            try await source.confirmLink(id, message.accountID)
                        }, compactPreview: true)
                    }.textSelection(.enabled).padding(18).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let error {
                ContentUnavailableView("Message unavailable", systemImage: "envelope",
                                       description: Text(verbatim: error))
            } else {
                ProgressView("Opening message…").frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: id) {
            do {
                if id == NotificationSample.id { message = NotificationSample.message; return }
                let result = try await source.load(id, accountID)
                try Task.checkCancellation()
                message = result
                // A background mail service can update SQLite without publishing this client's state.
                // Inspect one indexed row only while this panel is showing.
                while let visible = message {
                    try await Task.sleep(for: .seconds(2), tolerance: .milliseconds(500))
                    if let updated = try await source.refresh(visible) {
                        try Task.checkCancellation()
                        message = updated
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                message = nil
                self.error = error.localizedDescription
            }
        }
    }
}
