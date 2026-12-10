import Foundation
import MailIntelligence

public enum UnsubscribeBrowserResult: Equatable, Sendable {
    case confirmed(allMarketing: Bool)
    case requested
    case needsUser(String)
    case unavailable(String)
    case failed(String)
}

public protocol UnsubscribeBrowsing: Sendable {
    func unsubscribe(url: URL, recipient: String, allowCodex: Bool) async -> UnsubscribeBrowserResult
    func finish(url: URL, recipient: String) async -> UnsubscribeBrowserResult
}

public extension UnsubscribeBrowsing {
    func finish(url: URL, recipient: String) async -> UnsubscribeBrowserResult {
        .unavailable("The unsubscribe browser is unavailable.")
    }
}

public actor DaymailUnsubscribeBrowser: UnsubscribeBrowsing {
    private struct HandoffKey: Hashable { var url: URL; var recipient: String }
    // Page URLs and cookies can authorize an opt-out. Only the running app retains them.
    private var handoffs: [HandoffKey: (data: Data, expires: Date)] = [:]

    public init() {}

    public func unsubscribe(url: URL, recipient: String, allowCodex: Bool) async -> UnsubscribeBrowserResult {
        guard allowCodex else { return .needsUser("Finish in the private browser.") }
        guard let codex = CodexExecutable.path else {
            return .unavailable("Install the Codex CLI and sign in to automate browser steps.")
        }
        return await run(url: url, recipient: recipient, codex: codex)
    }

    public func finish(url: URL, recipient: String) async -> UnsubscribeBrowserResult {
        await run(url: url, recipient: recipient, codex: nil)
    }

    private func run(url: URL, recipient: String, codex: String?) async -> UnsubscribeBrowserResult {
        guard let resources = Bundle.main.resourceURL?.appendingPathComponent("NewsletterBrowser") else {
            return .unavailable("The browser is missing from this Daymail installation.")
        }
        let node = resources.appendingPathComponent("playwright/driver/node")
        guard FileManager.default.isExecutableFile(atPath: node.path) else {
            return .unavailable("The browser is missing from this Daymail installation.")
        }
        handoffs = handoffs.filter { $0.value.expires > Date() }
        let key = HandoffKey(url: url, recipient: recipient)
        let manual = codex == nil
        var input: [String: Any] = ["url": url.absoluteString, "recipient": recipient, "manual": manual]
        if let codex { input["codex"] = codex }
        if manual, let saved = handoffs.removeValue(forKey: key) {
            input["resume"] = try? JSONSerialization.jsonObject(with: saved.data)
        }
        let process = BrowserProcess()
        do {
            let request = try JSONSerialization.data(withJSONObject: input)
            let data = try await withTaskCancellationHandler {
                try await process.invoke(node: node, worker: resources.appendingPathComponent("worker.mjs"), request: request)
            } onCancel: { process.cancel() }
            guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failed("The browser closed before a result was available.")
            }
            switch reply["status"] as? String {
            case "confirmed":
                handoffs.removeValue(forKey: key)
                return .confirmed(allMarketing: reply["allMarketing"] as? Bool == true)
            case "requested":
                return .requested
            case "unavailable":
                return .unavailable("Sign in to the Codex CLI or finish in the private browser.")
            case "browserMissing":
                return .unavailable("Install Google Chrome in Applications to open the publisher’s preference center.")
            case "blocked":
                return .failed("This link does not lead to a public HTTPS page.")
            default:
                if let state = reply["resume"] as? [String: Any],
                   let saved = try? JSONSerialization.data(withJSONObject: state), saved.count <= 160_000 {
                    handoffs[key] = (saved, Date().addingTimeInterval(900))
                }
                return .needsUser("The publisher needs a manual step. Finish in the private browser.")
            }
        } catch {
            return .needsUser("The browser closed before it could verify the unsubscribe.")
        }
    }
}

private final class BrowserProcess: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
            if process.isRunning { process.terminate() }
        }
    }

    func invoke(node: URL, worker: URL, request: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                continuation.resume(with: Result { try execute(node: node, worker: worker, request: request) })
            }
        }
    }

    private func execute(node: URL, worker: URL, request: Data) throws -> Data {
        let input = Pipe(), output = Pipe()
        process.executableURL = node
        process.arguments = [worker.path]
        let env = ProcessInfo.processInfo.environment
        process.environment = [
            "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory(),
            "LANG": env["LANG"] ?? "en_US.UTF-8"
        ].merging(env.filter { $0.key == "CODEX_HOME" }) { first, _ in first }
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try process.run()
        }
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { process.waitUntilExit() }
        }
        try input.fileHandleForWriting.write(contentsOf: request)
        try input.fileHandleForWriting.close()
        return try output.fileHandleForReading.readToEnd() ?? Data()
    }
}
