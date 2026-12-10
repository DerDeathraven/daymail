import SwiftUI
import AppKit
import DaymailBridge

final class DaymailDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct DaymailApp: App {
    @NSApplicationDelegateAdaptor(DaymailDelegate.self) private var delegate
    @StateObject private var client: MailClient
    @StateObject private var desk: Desk

    init() {
        let client: MailClient
        if let path = ProcessInfo.processInfo.environment["DAYMAIL_DATA_DIRECTORY"], !path.isEmpty {
            client = MailClient(directory: URL(fileURLWithPath: path, isDirectory: true))
        } else {
            client = MailClient()
        }
        _client = StateObject(wrappedValue: client)
        _desk = StateObject(wrappedValue: Desk(client: client))
    }

    var body: some Scene {
        Window("Daymail", id: "mail") {
            Workspace()
                .environmentObject(client)
                .environmentObject(desk)
                .frame(minWidth: 950, minHeight: 590)
                .onOpenURL { desk.openMailURL($0) }
        }
        .defaultSize(width: 1240, height: 790)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Message") { desk.compose() }.keyboardShortcut("n")
            }
            CommandMenu("Mailbox") {
                Button("Get Mail") { Task { await desk.sync() } }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Find Messages") { NotificationCenter.default.post(name: .focusMailSearch, object: nil) }.keyboardShortcut("f")
                Divider()
                ForEach(Array([Destination.mail(.attention), .mail(.inbox), .mail(.review)].enumerated()), id: \.offset) { index, destination in
                    Button(destination.title) { desk.location = destination }.keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
            }
        }
        Settings {
            Preferences()
                .environmentObject(client)
                .environmentObject(desk)
        }
    }
}
