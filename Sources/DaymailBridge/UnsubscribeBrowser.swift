import Darwin
import Foundation
import MailIntelligence

public enum UnsubscribeBrowserReadiness: String, Sendable {
    case ready, helperMissing, browserMissing, launchFailed

    public var isReady: Bool { self == .ready }

    public var message: String {
        switch self {
        case .ready: "Daymail opened a blank page in its private unsubscribe browser."
        case .helperMissing: "Daymail’s Playwright helper is missing or damaged. Reinstall Daymail in Applications, then run the check again."
        case .browserMissing: "Daymail couldn’t find Chrome. Install Google Chrome in Applications, then run the check again."
        case .launchFailed: "Daymail couldn’t start its private browser session. Open Chrome once to check that it runs, then retry in Daymail."
        }
    }

    public var repairPrompt: String? {
        let task: String
        switch self {
        case .ready: return nil
        case .helperMissing:
            task = "Check that Daymail.app has its bundled NewsletterBrowser worker, Node, Playwright driver, and decision schema. Help me reinstall an intact copy from Daymail’s release if needed."
        case .browserMissing:
            task = "Help me install the official Google Chrome for Mac in /Applications so Daymail can open a fresh browser session."
        case .launchFailed:
            task = "Check whether Chrome can open and whether this installation of Daymail can launch its bundled Playwright helper and local browser proxy. Help me fix the failing component."
        }
        return "Help me set up the newsletter unsubscribe browser in Daymail on my Mac. " + task
            + " Verify the repair by rerunning Daymail’s browser check. Use only a blank test page. Keep my mail, account details, subscriptions, and browser profiles private."
    }
}

public enum UnsubscribeBrowserResult: Equatable, Sendable {
    case confirmed(allMarketing: Bool)
    case requested
    case needsUser(String)
    case unavailable(String)
    case failed(String)
}

public protocol UnsubscribeBrowsing: Sendable {
    func checkReadiness() async -> UnsubscribeBrowserReadiness
    func unsubscribe(url: URL, recipient: String, allowCodex: Bool) async -> UnsubscribeBrowserResult
    func finish(url: URL, recipient: String) async -> UnsubscribeBrowserResult
}

public extension UnsubscribeBrowsing {
    func checkReadiness() async -> UnsubscribeBrowserReadiness { .helperMissing }
    func finish(url: URL, recipient: String) async -> UnsubscribeBrowserResult {
        .unavailable("The unsubscribe browser is unavailable.")
    }
}

public extension MailClient {
    func checkUnsubscribeBrowser() async -> UnsubscribeBrowserReadiness {
        await environment.unsubscribeBrowser.checkReadiness()
    }
}

public actor DaymailUnsubscribeBrowser: UnsubscribeBrowsing {
    private struct HandoffKey: Hashable { var url: URL; var recipient: String }
    // Page URLs and cookies can authorize an opt-out. Only the running app retains them.
    private var handoffs: [HandoffKey: (data: Data, expires: Date)] = [:]

    private let resources: URL?
    private let probeTimeout: TimeInterval

    public init() {
        self.init(resources: Bundle.main.resourceURL?.appendingPathComponent("NewsletterBrowser"))
    }

    init(resources: URL?, probeTimeout: TimeInterval = 20) {
        self.resources = resources
        self.probeTimeout = probeTimeout
    }

    private var helper: (node: URL, worker: URL)? {
        guard let resources else { return nil }
        let files = FileManager.default
        let node = resources.appendingPathComponent("playwright/driver/node")
        guard files.isExecutableFile(atPath: node.path),
              ["worker.mjs", "public-proxy.mjs", "playwright/driver/package/index.mjs"].allSatisfy({
                  files.isReadableFile(atPath: resources.appendingPathComponent($0).path)
              }) else { return nil }
        return (node, resources.appendingPathComponent("worker.mjs"))
    }

    public func checkReadiness() async -> UnsubscribeBrowserReadiness {
        guard let helper else { return .helperMissing }
        let process = BrowserProcess()
        do {
            let data = try await withTaskCancellationHandler {
                try await process.invoke(node: helper.node, worker: helper.worker,
                    request: Data(#"{"operation":"checkBrowser"}"#.utf8), timeout: probeTimeout)
            } onCancel: { process.cancel() }
            guard let reply = try? JSONDecoder().decode([String: String].self, from: data),
                  let status = reply["status"].flatMap(UnsubscribeBrowserReadiness.init(rawValue:))
            else { return .helperMissing }
            return status
        } catch is BrowserProcess.Timeout {
            return .launchFailed
        } catch {
            return .helperMissing
        }
    }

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
        guard let helper else { return .unavailable(UnsubscribeBrowserReadiness.helperMissing.message) }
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
                try await process.invoke(node: helper.node, worker: helper.worker, request: request)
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
            case "browserMissing", "helperMissing", "launchFailed":
                let issue = UnsubscribeBrowserReadiness(rawValue: reply["status"] as? String ?? "")
                return .unavailable((issue ?? .helperMissing).message)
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
    struct Timeout: Error {}
    private let lock = NSLock()
    private let process = Process()
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
            if process.isRunning { process.terminate() }
        }
    }

    func invoke(node: URL, worker: URL, request: Data, timeout: TimeInterval? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                continuation.resume(with: Result { try execute(node: node, worker: worker, request: request, timeout: timeout) })
            }
        }
    }

    private func execute(node: URL, worker: URL, request: Data, timeout: TimeInterval?) throws -> Data {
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
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try input.fileHandleForWriting.write(contentsOf: request)
        try input.fileHandleForWriting.close()
        if let timeout {
            // A damaged or mismatched helper might never emit a reply or honor its own deadline.
            let deadline = ContinuousClock.now + .seconds(timeout)
            while process.isRunning {
                if ContinuousClock.now >= deadline || lock.withLock({ cancelled }) {
                    process.terminate()
                    Thread.sleep(forTimeInterval: 0.3)
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    throw Timeout()
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            // A single short reply fits in the pipe. A descendant holding the writer must not stall setup.
            let fd = output.fileHandleForReading.fileDescriptor
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw CocoaError(.fileReadUnknown) }
            var bytes = [UInt8](repeating: 0, count: 1024)
            let count = read(fd, &bytes, bytes.count)
            guard count > 0, count < bytes.count, process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
            return Data(bytes.prefix(count))
        }
        return try output.fileHandleForReading.readToEnd() ?? Data()
    }
}
