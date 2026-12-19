import Sparkle
import SwiftUI

/// Owned by the foreground app for the lifetime of a distribution build.
@MainActor
final class SoftwareUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil
    )
    @Published private(set) var canCheck = false
    @Published private(set) var checksAutomatically = false
    @Published private(set) var installsAutomatically = false
    @Published private(set) var readyVersion: String?
    private(set) var installing = false

    override init() {
        super.init()
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$checksAutomatically)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$installsAutomatically)
        controller.startUpdater()
    }

    func check() { controller.updater.checkForUpdates() }
    func setChecks(_ enabled: Bool) { controller.updater.automaticallyChecksForUpdates = enabled }
    func setInstalls(_ enabled: Bool) { controller.updater.automaticallyDownloadsUpdates = enabled }
    func dismissNotice() { readyVersion = nil }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        // Reject even Sparkle's reduced-functionality fallback for unverifiable feeds.
        guard item.signingValidationStatus == .succeeded else {
            throw NSError(domain: "Daymail.Updates", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Daymail couldn’t verify the update information. Try again later."
            ])
        }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock: @escaping () -> Void) -> Bool {
        installing = true
        readyVersion = "\(item.displayVersionString) (build \(item.versionString))"
        // Let Sparkle retain control of the installer and its standard review dialog.
        return false
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        installing = true
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        readyVersion = nil
        if choice == .skip { installing = false }
    }
}

struct CheckForUpdatesButton: View {
    @ObservedObject var updates: SoftwareUpdates

    var body: some View {
        Button("Check for Updates…", action: updates.check)
            .disabled(!updates.canCheck)
    }
}

struct UpdateSettings: View {
    @ObservedObject var updates: SoftwareUpdates

    var body: some View {
        Section("Software updates") {
            Toggle("Check for updates automatically", isOn: Binding(
                get: { updates.checksAutomatically }, set: updates.setChecks))
            Toggle("Download and install updates when Daymail quits", isOn: Binding(
                get: { updates.checksAutomatically && updates.installsAutomatically }, set: updates.setInstalls))
                .disabled(!updates.checksAutomatically)
            CheckForUpdatesButton(updates: updates)
        }
    }
}

struct UpdateNotice: View {
    @ObservedObject var updates: SoftwareUpdates

    var body: some View {
        if let version = updates.readyVersion {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Daymail \(version) is ready").font(.headline)
                    Text("The update will install when you quit Daymail.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Review Update…", action: updates.check).disabled(!updates.canCheck)
                Button("Dismiss", systemImage: "xmark", action: updates.dismissNotice)
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.bar)
            .overlay(alignment: .bottom) { Divider() }
        }
    }
}
