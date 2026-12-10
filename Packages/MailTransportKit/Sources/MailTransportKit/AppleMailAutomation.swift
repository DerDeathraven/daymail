import Darwin
import Foundation

public struct AppleMailAccount: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let addresses: [String]

    public init(id: String, name: String, addresses: [String]) {
        self.id = id
        self.name = name
        self.addresses = addresses
    }
}

public enum AppleMailAutomationError: Error, LocalizedError, Equatable {
    case permissionDenied, accountUnavailable, unavailable, invalidResponse, unsupported, sizeLimit

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Allow Daymail to control Mail in System Settings → Privacy & Security → Automation."
        case .accountUnavailable:
            "The linked account or sending address is unavailable in Apple Mail. Check its Internet Accounts settings."
        case .unavailable:
            "Apple Mail could not complete the request. Open Mail and check the account."
        case .invalidResponse:
            "Apple Mail returned an unexpected response. Synchronize and try again."
        case .unsupported:
            "Apple Mail does not support this operation through its automation interface."
        case .sizeLimit:
            "This Apple Mail request exceeds Daymail’s size limit."
        }
    }
}

/// Mail's numeric record IDs are local to its database. Bind each mutation to
/// the envelope Daymail previously cached, including across application restarts.
public struct AppleMailMessageIdentity: Codable, Equatable, Sendable {
    public let messageID: String?
    public let subject: String
    public let sender: String
    public let timestamp: Double

    public init(messageID: String?, subject: String, sender: String, date: Date) {
        let trimmed = messageID?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        self.messageID = trimmed?.isEmpty == false ? trimmed : nil
        self.subject = subject
        self.sender = sender
        self.timestamp = date.timeIntervalSince1970.rounded(.towardZero)
    }
}

/// Mail needs the original account-scoped message to create a threaded reply.
public struct AppleMailReplyTarget: Codable, Sendable {
    public let accountID: String
    public let location: RemoteLocation
    public let identity: AppleMailMessageIdentity

    public init(accountID: String, location: RemoteLocation, identity: AppleMailMessageIdentity) {
        self.accountID = accountID
        self.location = location
        self.identity = identity
    }
}

public protocol IdentityCheckedMailTransport: MailTransport {
    func fetch(folder: String, uidValidity: UInt32, uid: UInt32, includeBody: Bool,
               expecting: AppleMailMessageIdentity) async throws -> RemoteMessage
    func move(folder: String, uidValidity: UInt32, uid: UInt32, to: String,
              expecting: AppleMailMessageIdentity) async throws -> RemoteLocation?
    func setFlags(folder: String, uidValidity: UInt32, uid: UInt32, isRead: Bool?, isFlagged: Bool?,
                  expecting: AppleMailMessageIdentity) async throws
}

struct AppleMailDraft: Encodable, Sendable {
    let from: String
    let to, cc, bcc: [String]
    let subject, text: String
    let attachmentPaths: [String]
}

struct AppleMailRequest: Encodable, Sendable {
    let op: String
    var accountID: String?
    var folder: String?
    var uid: UInt32?
    var uids: [UInt32]?
    var body: Bool?
    var destination: String?
    var text: String?
    var messageID: String?
    var read: Bool?
    var flagged: Bool?
    var expected: AppleMailMessageIdentity?
    var draft: AppleMailDraft?
}

typealias AppleMailExecutor = @Sendable (AppleMailRequest) async throws -> Data

/// Process status is shared only to interrupt an outstanding Apple event when a
/// task is cancelled, a response exceeds its budget, or the timeout expires.
private final class Invocation: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var stopped = false

    func launch() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { throw CancellationError() }
        try process.run()
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        if process.isRunning { process.terminate() }
    }
}

enum AppleMailScript {
    static func run(_ request: AppleMailRequest) async throws -> Data {
        guard let script = Bundle.module.url(forResource: "AppleMail", withExtension: "js", subdirectory: "Resources")
        else { throw AppleMailAutomationError.unavailable }
        return try await execute(script: script, input: JSONEncoder().encode(request),
                                 responseLimit: request.body == true ? 72 * 1_024 * 1_024 : 12 * 1_024 * 1_024)
    }

    static func execute(script: URL, input: Data, responseLimit: Int) async throws -> Data {
        guard input.count <= 40 * 1_024 * 1_024 else { throw AppleMailAutomationError.sizeLimit }
        let call = Invocation()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                let reader = Pipe()
                let writer = Pipe()
                let process = call.process
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-l", "JavaScript", script.path]
                process.standardInput = writer
                process.standardOutput = reader
                // A scripting error can contain an account name or part of the original message.
                process.standardError = FileHandle.nullDevice
                let stream = writer.fileHandleForWriting
                guard fcntl(stream.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                    throw AppleMailAutomationError.unavailable
                }
                try call.launch()
                let timeout = DispatchWorkItem { call.stop() }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 120, execute: timeout)
                defer {
                    timeout.cancel()
                    try? reader.fileHandleForReading.close()
                    call.stop()
                    process.waitUntilExit()
                }
                // Read stdout concurrently with feeding stdin to avoid both pipe buffers filling.
                DispatchQueue.global(qos: .utility).async {
                    defer { try? stream.close() }
                    try? stream.write(contentsOf: input)
                }
                var data = Data()
                while let chunk = try reader.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
                    guard chunk.count <= responseLimit - data.count else { throw AppleMailAutomationError.sizeLimit }
                    data.append(chunk)
                }
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw AppleMailAutomationError.unavailable }
                return data
            }.value
        } onCancel: { call.stop() }
    }
}
