import AppKit
import CryptoKit
import Darwin
import Foundation

public struct AlertEnvelope: Codable, Sendable {
    public let id, accountID, sender, subject: String

    public init(id: String, accountID: String, sender: String, subject: String) {
        self.id = id
        self.accountID = accountID
        self.sender = sender
        self.subject = subject
    }
}

public struct AlertPreviewTarget: Codable, Equatable, Sendable {
    public let id, accountID: String
    private let receipt: UUID
    private let promote: Bool?
    public let composeURL: URL?
    public var openFull: Bool { promote == true }

    public init(id: String, accountID: String, openFull: Bool = false, composeURL: URL? = nil) {
        self.id = id
        self.accountID = accountID
        receipt = UUID()
        promote = openFull ? true : nil
        self.composeURL = composeURL
    }
}

public struct AlertAccountAccess: Codable, Sendable {
    public let id: String
    public let appleMailID: String?

    public init(id: String, appleMailID: String?) {
        self.id = id
        self.appleMailID = appleMailID
    }
}

public enum AlertServiceCommand: Codable, Sendable {
    case status, authorize, test, yieldWorker
    case setBackgroundAllowed(Bool)
    case preflight([AlertAccountAccess])
    case send(AlertEnvelope)
    case workerStatus(String?)
    case loadPreview(AlertPreviewTarget), confirmPreviewLink(AlertPreviewTarget)
    case refreshPreview(Data)
}

public struct AlertServiceReply: Codable, Sendable {
    public var authorization = "unknown"
    public var alertStyle = "none"
    public var alertsEnabled = false
    public var soundEnabled = false
    public var workerProblem: String?
    public var blockedAccountIDs: [String] = []
    public var previewData: Data?
    public var confirmLink: Bool?
    public var error: String?
    public init() {}
}

public struct AlertServiceError: Error, LocalizedError, Sendable {
    public let errorDescription: String?
    public init(_ description: String) { errorDescription = description }
}

/// One lock per actual mail store. Kernel releases it on owner exit, including a crash.
public final class AlertStoreLease: Sendable {
    private let fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { Darwin.close(fd) }

    public static func acquire(in directory: URL) throws -> AlertStoreLease? {
        try acquire(directory: directory, name: ".mail-owner.lock", blocking: false)
    }

    /// Hold from before requesting handoff until the foreground app exits. This
    /// signals priority across installations, but never grants database access.
    public static func claimForeground(in directory: URL) throws -> AlertStoreLease? {
        try acquire(directory: directory, name: ".mail-foreground.lock", blocking: false)
    }

    public static func foregroundRequested(in directory: URL) throws -> Bool {
        try claimForeground(in: directory) == nil
    }

    fileprivate static func acquire(directory: URL, name: String, blocking: Bool) throws -> AlertStoreLease? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(directory.appendingPathComponent(name).path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        while flock(fd, blocking ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            Darwin.close(fd)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        return AlertStoreLease(fd: fd)
    }
}

public enum MailAlertService {
    public static let id = "local.daymail.client.mailservice"
    public static let mainID = "local.daymail.client"
    public static let enabledKey = "Daymail.alerts.enabled"
    public static let modeKey = "Daymail.alerts.mode"
    public static let backgroundKey = "Daymail.alerts.background"
    public static let previewChanged = Notification.Name("local.daymail.client.alert-preview")

    private static func argument(_ key: String) -> String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: key), args.indices.contains(index + 1), !args[index + 1].isEmpty else { return nil }
        return args[index + 1]
    }

    private static var directoryOverride: String? {
        if let directory = argument("--daymail-data-directory") { return directory }
        return ProcessInfo.processInfo.environment["DAYMAIL_DATA_DIRECTORY"].flatMap { $0.isEmpty ? nil : $0 }
    }

    public static var foregroundOnly: Bool {
        CommandLine.arguments.contains("--daymail-alert-foreground-only") ||
            ProcessInfo.processInfo.environment["DAYMAIL_ALERT_FOREGROUND_ONLY"] == "1"
    }

    public static var fixtureMainPID: Int32? {
        (argument("--daymail-alert-main-pid") ?? ProcessInfo.processInfo.environment["DAYMAIL_ALERT_MAIN_PID"]).flatMap(Int32.init)
    }

    public static var dataDirectory: URL {
        if let path = directoryOverride {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Daymail", isDirectory: true)
    }

    public static var isolated: Bool {
        directoryOverride != nil
    }

    private static let storeTag: String = {
        let digest = SHA256.hash(data: Data(dataDirectory.standardizedFileURL.path.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    public static var defaults: UserDefaults {
        guard let suite = defaultsSuite(forHost: Bundle.main.bundleIdentifier, fixtureTag: isolated ? storeTag : nil)
        else { return .standard }
        return UserDefaults(suiteName: suite)!
    }

    static func defaultsSuite(forHost bundleID: String?, fixtureTag: String?) -> String? {
        if let fixtureTag { return mainID + ".fixture." + fixtureTag }
        // Foundation reserves the host's own bundle identifier for its standard defaults.
        return bundleID == mainID ? nil : mainID
    }

    /// Fixture apps share the production bundle ID when exercising the signed IPC
    /// path, so also isolate all helper state, including receipts and approval.
    public static var helperDefaults: UserDefaults {
        isolated ? UserDefaults(suiteName: id + ".fixture." + storeTag)! : UserDefaults.standard
    }

    public static var notificationScope: String { isolated ? storeTag : "personal" }

    public static var containingApplication: URL {
        if Bundle.main.bundleIdentifier == id {
            // Daymail.app/Contents/Library/LoginItems/DaymailMailService.app
            return (0..<4).reduce(Bundle.main.bundleURL) { result, _ in result.deletingLastPathComponent() }
        }
        return Bundle.main.bundleURL
    }

    public static var helperApplication: URL {
        containingApplication.appendingPathComponent("Contents/Library/LoginItems/DaymailMailService.app")
    }

    static var socketDirectory: URL {
        // Darwin's sockaddr_un has a 104-byte path field. Use the user ID and a
        // hash of the store path so isolated test stores cannot consume live messages.
        return URL(fileURLWithPath: "/tmp/daymail-\(getuid())-\(storeTag)", isDirectory: true)
    }

    private static var routeDirectory: URL { dataDirectory.appendingPathComponent(".notification-routes", isDirectory: true) }
    private static var pendingPreviewURL: URL { routeDirectory.appendingPathComponent("pending.json") }

    public static func recordPreview(_ target: AlertPreviewTarget) throws {
        guard let lease = try AlertStoreLease.acquire(directory: routeDirectory, name: ".preview.lock", blocking: true) else { return }
        try withExtendedLifetime(lease) {
            try JSONEncoder().encode(target).write(to: pendingPreviewURL, options: [.atomic])
        }
    }

    public static func peekPreview() -> AlertPreviewTarget? {
        guard let data = try? Data(contentsOf: pendingPreviewURL) else { return nil }
        return try? JSONDecoder().decode(AlertPreviewTarget.self, from: data)
    }

    public static func consumePreview(_ target: AlertPreviewTarget) {
        guard let lease = try? AlertStoreLease.acquire(directory: routeDirectory, name: ".preview.lock", blocking: true) else { return }
        withExtendedLifetime(lease) {
            if peekPreview() == target { try? FileManager.default.removeItem(at: pendingPreviewURL) }
        }
    }

    public static func request(_ command: AlertServiceCommand, worker: Bool = false) async throws -> AlertServiceReply {
        try await Task.detached {
            try AlertSocket.exchange(command, worker: worker)
        }.value
    }
}
