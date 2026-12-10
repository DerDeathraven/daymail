import Darwin
import Foundation

/// Finder-launched applications typically have a shorter PATH than a Terminal session.
public enum CodexExecutable {
  public static var path: String? {
    let candidates = [
      "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
      "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
    ] + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
      .filter { $0.hasPrefix("/") }.map { String($0) + "/codex" }
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
  }
}

public enum CodexCLIStatus: Equatable, Sendable {
  case ready, unavailable, incompatible, isolation, authentication, failed

  public var message: String {
    switch self {
    case .ready: "Codex CLI is signed in with ChatGPT."
    case .unavailable: "Install Codex CLI or the ChatGPT desktop app."
    case .incompatible: "Update Codex CLI to a version that supports isolated, structured requests."
    case .isolation: "macOS could not isolate Codex CLI. Open Daymail directly on this Mac and try again."
    case .authentication: "Run codex login in Terminal and choose Sign in with ChatGPT."
    case .failed: "Codex CLI did not respond. Check its installation and try again."
    }
  }
}

public enum CodexCLIError: LocalizedError, Equatable, Sendable {
  case unavailable, incompatible, isolation, authentication, quota, timeout, invalidOutput, failed

  public var errorDescription: String? {
    switch self {
    case .unavailable: CodexCLIStatus.unavailable.message
    case .incompatible: CodexCLIStatus.incompatible.message
    case .isolation: CodexCLIStatus.isolation.message
    case .authentication: CodexCLIStatus.authentication.message
    case .quota: "Your Codex usage limit has been reached. Try again after it resets."
    case .timeout: "Codex CLI timed out. Try again later."
    case .invalidOutput: "Codex CLI returned an invalid result."
    case .failed: "Codex CLI could not complete the request."
    }
  }
}

public struct CodexCLIAnalysis: CodexAnalysis {
  private let locate: @Sendable () -> String?
  private let timeout: TimeInterval
  private let probeTimeout: TimeInterval
  private let codexHome: URL

  public init() {
    self.init(locate: { CodexExecutable.path })
  }

  init(locate: @escaping @Sendable () -> String?, timeout: TimeInterval = 90, probeTimeout: TimeInterval = 8,
       codexHome: URL? = nil) {
    self.locate = locate
    self.timeout = timeout
    self.probeTimeout = probeTimeout
    let configured = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { path in
      path.hasPrefix("/") ? URL(fileURLWithPath: path) : nil
    }
    self.codexHome = codexHome ?? configured ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
  }

  public func status() async -> CodexCLIStatus {
    do {
      _ = try await withSession { session in try await session.prepare() }
      return .ready
    } catch CodexCLIError.unavailable { return .unavailable }
    catch CodexCLIError.incompatible { return .incompatible }
    catch CodexCLIError.isolation { return .isolation }
    catch CodexCLIError.authentication { return .authentication }
    catch { return .failed }
  }

  public func respond(
    to request: SanitizedCodexRequest, beforeDispatch: @Sendable () async throws -> Void
  ) async throws -> String {
    try await withSession { session in
      let arguments = try await session.prepare()
      let schema = session.directory.appendingPathComponent("schema.json")
      try request.schema.write(to: schema)
      try Task.checkCancellation()
      try await beforeDispatch()
      try Task.checkCancellation()
      let result = try await session.run(arguments + ["--output-schema", schema.path, "-"],
                                         input: request.stdin, timeout: timeout)
      guard result.status == 0 else { throw Self.failure(for: result.error) }
      guard let string = String(data: result.output, encoding: .utf8),
            (try? JSONSerialization.jsonObject(with: result.output)) is [String: Any]
      else { throw CodexCLIError.invalidOutput }
      return string.trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  private static func failure(for error: Data) -> CodexCLIError {
    let diagnostic = String(decoding: error, as: UTF8.self).lowercased()
    if ["usage limit", "usage_limit", "rate limit", "rate_limit", "quota exceeded", "429 too many requests"]
      .contains(where: diagnostic.contains) { return .quota }
    if ["not logged in", "please sign in", "401 unauthorized", "refresh token", "token_expired"]
      .contains(where: diagnostic.contains) { return .authentication }
    return .failed
  }

  private func withSession<T>(_ operation: (Session) async throws -> T) async throws -> T {
    guard let executable = locate() else { throw CodexCLIError.unavailable }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("daymail-codex-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                           attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    guard FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec") else { throw CodexCLIError.isolation }
    return try await operation(Session(executable: executable, directory: directory, probeTimeout: probeTimeout,
                                       codexHome: codexHome, sandboxArguments: Self.sandboxArguments(codexHome: codexHome)))
  }

  // The CLI's --ignore-user-config and project_doc_max_bytes do not suppress a global
  // AGENTS.md. Mask the host's instruction and extension sources without touching the
  // auth store, which the user's CLI must be able to refresh in its original location.
  private static func sandboxArguments(codexHome: URL) -> [String] {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let sources = ["AGENTS.md", "AGENTS.override.md", "skills", "memories", "plugins", "hooks.json", "hooks", "rules", "prompts"]
      .map { codexHome.appendingPathComponent($0) } + [home.appendingPathComponent(".agents/skills")]
    // Seatbelt matches the kernel spelling (/private/var rather than /var). Foundation's
    // resolvingSymlinksInPath can shorten that spelling back to the user-facing alias.
    func physicalPath(_ url: URL) -> String {
      if let pointer = Darwin.realpath(url.path, nil) {
        defer { free(pointer) }
        return String(cString: pointer)
      }
      guard url.path != "/" else { return "/" }
      return (physicalPath(url.deletingLastPathComponent()) as NSString).appendingPathComponent(url.lastPathComponent)
    }
    let paths = Set(sources.flatMap { [$0.path, physicalPath($0)] }).sorted()
    // Paths travel as sandbox parameters, never as executable profile source.
    let filters = paths.indices.map { "(subpath (param \"PRIVATE_\($0)\"))" }.joined(separator: " ")
    var arguments = paths.enumerated().flatMap { ["-D", "PRIVATE_\($0.offset)=\($0.element)"] }
    arguments += ["-p", "(version 1) (allow default) (deny file-read* file-write* \(filters))"]
    return arguments
  }

  private struct Session: Sendable {
    let executable: String
    let directory: URL
    let probeTimeout: TimeInterval
    let codexHome: URL
    let sandboxArguments: [String]

    func prepare() async throws -> [String] {
      let help = try await run(["exec", "--help"], timeout: probeTimeout)
      let flags = String(decoding: help.output, as: UTF8.self)
      guard help.status == 0, ["--ephemeral", "--ignore-user-config", "--ignore-rules", "--output-schema", "--strict-config"]
        .allSatisfy(flags.contains) else { throw CodexCLIError.incompatible }
      let authStore = ["-c", "cli_auth_credentials_store=\"auto\""]
      // A key-based login also exits zero and its diagnostic contains a key fragment.
      // Keep that diagnostic private and require the specific subscription method.
      let login = try await run(authStore + ["login", "status"], timeout: probeTimeout)
      guard login.status == 0,
            String(decoding: login.error + login.output, as: UTF8.self).split(whereSeparator: \.isNewline)
              .contains("Logged in using ChatGPT") else { throw CodexCLIError.authentication }
      let listing = try await run(["features", "list"], timeout: probeTimeout)
      let features = Set(String(decoding: listing.output, as: UTF8.self).split(whereSeparator: \.isNewline)
        .compactMap { $0.split(whereSeparator: \.isWhitespace).first.map(String.init) })
      let required = ["shell_tool", "unified_exec", "apps", "plugins", "hooks", "browser_use", "computer_use", "multi_agent", "code_mode", "image_generation"]
      guard listing.status == 0, required.allSatisfy(features.contains) else { throw CodexCLIError.incompatible }
      let optional = ["in_app_browser", "browser_use_external", "multi_agent_v2", "imagegenext", "view_image", "remote_plugin", "tool_suggest", "skill_mcp_dependency_install", "memories", "shell_snapshot", "workspace_dependencies", "enable_mcp_apps", "request_permissions_tool", "artifact", "goals"]
      var arguments = ["-a", "never", "exec", "--strict-config", "--ignore-user-config", "--ignore-rules",
                       "--skip-git-repo-check", "--ephemeral", "--color", "never"] + authStore
      for setting in ["forced_login_method=\"chatgpt\"", "model_provider=\"openai\"", "web_search=\"disabled\"",
                      "default_permissions=\"daymail\"", "permissions.daymail.filesystem={\":workspace_roots\"=\"read\"}",
                      "permissions.daymail.network.enabled=false", "project_doc_max_bytes=0", "project_root_markers=[]",
                      "skills.include_instructions=false", "mcp_servers={}", "analytics.enabled=false", "history.persistence=\"none\""] {
        arguments += ["-c", setting]
      }
      for feature in required + optional.filter(features.contains) { arguments += ["--disable", feature] }
      return arguments
    }

    func run(_ arguments: [String], input: Data = Data(), timeout: TimeInterval) async throws -> ProcessResult {
      let cancellation = CancellationFlag()
      // Explicit allowlist keeps API keys, endpoint overrides, inherited traces and plugin settings out.
      // npm launchers resolve node via /usr/bin/env. The install's own bin directory
      // supports Homebrew and version-managed Node without inheriting the caller's PATH.
      let binDirectory = URL(fileURLWithPath: executable).deletingLastPathComponent().path
      var environment = ["HOME": NSHomeDirectory(), "PATH": binDirectory + ":/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
                         "TMPDIR": directory.path, "CODEX_SQLITE_HOME": directory.path, "RUST_LOG": "error"]
      environment["CODEX_HOME"] = codexHome.path
      let childEnvironment = environment
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          DispatchQueue.global(qos: .utility).async {
            continuation.resume(with: Result {
              let result = try runProcess(executable: "/usr/bin/sandbox-exec",
                             arguments: sandboxArguments + [executable, "-c", "log_dir=" + directory.path] + arguments, directory: directory,
                             environment: childEnvironment, input: input, timeout: timeout, cancellation: cancellation)
              if result.status != 0, String(decoding: result.error, as: UTF8.self).hasPrefix("sandbox-exec:") {
                throw CodexCLIError.isolation
              }
              return result
            })
          }
        }
      } onCancel: { cancellation.cancel() }
    }
  }
}

private final class CancellationFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  func cancel() { lock.withLock { cancelled = true } }
  func check() throws { if lock.withLock({ cancelled }) { throw CancellationError() } }
}

private struct ProcessResult: Sendable {
  var status: Int32 = -1
  var output = Data()
  var error = Data()
}

/// Pump all three pipes together. Neither a full pipe nor a stalled child can block the caller
/// indefinitely, including a child that exits without reading input or leaves an inherited pipe open.
private func runProcess(executable: String, arguments: [String], directory: URL,
                        environment: [String: String], input: Data, timeout: TimeInterval,
                        cancellation: CancellationFlag) throws -> ProcessResult {
  let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
  process.executableURL = URL(fileURLWithPath: executable)
  process.arguments = arguments
  process.environment = environment
  process.currentDirectoryURL = directory
  process.standardInput = stdin
  process.standardOutput = stdout
  process.standardError = stderr
  let writer = stdin.fileHandleForWriting
  let readers = [stdout.fileHandleForReading, stderr.fileHandleForReading]
  let inputFD = writer.fileDescriptor
  let descriptors = [inputFD] + readers.map(\.fileDescriptor)
  for fd in descriptors {
    guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw CodexCLIError.failed }
  }
  guard fcntl(inputFD, F_SETNOSIGPIPE, 1) != -1 else { throw CodexCLIError.failed }
  let deadline = ProcessInfo.processInfo.systemUptime + timeout
  try cancellation.check()
  do { try process.run() } catch { throw CodexCLIError.unavailable }
  defer {
    for handle in readers { try? handle.close() }
    try? writer.close()
    if process.isRunning {
      let pid = process.processIdentifier
      // Foundation normally starts a fresh process group. Only signal a group led by this child.
      _ = Darwin.kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
      process.waitUntilExit()
    }
  }
  var result = ProcessResult()
  var written = 0
  var inputOpen = true
  var openReaders = [true, true]
  var buffer = [UInt8](repeating: 0, count: 8192)
  while true {
    try cancellation.check()
    guard ProcessInfo.processInfo.systemUptime < deadline else { throw CodexCLIError.timeout }
    if inputOpen, written == input.count {
      try writer.close()
      inputOpen = false
    }
    var fds = descriptors.enumerated().map { index, fd in
      let active = index == 0 ? inputOpen : openReaders[index - 1]
      return pollfd(fd: active ? fd : -1, events: Int16(index == 0 ? POLLOUT : POLLIN), revents: 0)
    }
    let running = process.isRunning
    let available = poll(&fds, nfds_t(fds.count), running ? 40 : 0)
    if available < 0 {
      if errno == EINTR { continue }
      throw CodexCLIError.failed
    }
    if !running, available == 0 { break }
    if fds[0].revents != 0 {
      let count = input.withUnsafeBytes { bytes in
        Darwin.write(inputFD, bytes.baseAddress!.advanced(by: written), min(input.count - written, buffer.count))
      }
      if count > 0 { written += count }
      else if count < 0, errno != EAGAIN && errno != EINTR { try writer.close(); inputOpen = false }
    }
    for i in readers.indices where fds[i + 1].revents != 0 {
      let count = Darwin.read(descriptors[i + 1], &buffer, buffer.count)
      if count <= 0 {
        if count == 0 || (errno != EAGAIN && errno != EINTR) { openReaders[i] = false }
      } else if i == 0 {
        guard result.output.count + count <= 128 * 1024 else { throw CodexCLIError.invalidOutput }
        result.output.append(contentsOf: buffer.prefix(count))
      } else {
        result.error.append(contentsOf: buffer.prefix(count))
        if result.error.count > 16 * 1024 { result.error.removeFirst(result.error.count - 16 * 1024) }
      }
    }
  }
  result.status = process.terminationStatus
  return result
}
