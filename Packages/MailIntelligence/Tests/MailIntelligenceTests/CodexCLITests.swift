import Darwin
import Foundation
import XCTest
@testable import MailIntelligence

final class CodexCLITests: XCTestCase {
  private func request() throws -> SanitizedCodexRequest {
    let message = MessageEvidence(id: "local-id", sender: "Private Example", subject: "Invoice", body: "Please review the invoice")
    return try PrivacyFilter.prepare(redacted: .init(excerpts: [message.body], question: ""),
      originals: [.prepare(message, reference: 1, limit: 500)], aliases: [], task: .summary, mode: .codex).codexRequest()
  }

  /// The subprocess records only synthetic test inputs, in a directory owned by this test.
  private struct Fixture {
    let directory: URL
    let binary: URL
    let codexHome: URL
    init(login: String = "Logged in using ChatGPT", exec: String = "echo '{\"answer\":\"ok\"}'") throws {
      directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      binary = directory.appendingPathComponent("codex")
      codexHome = directory.appendingPathComponent("codex-home")
      let memories = codexHome.appendingPathComponent("memories")
      try FileManager.default.createDirectory(at: memories, withIntermediateDirectories: true)
      let userNotes = directory.appendingPathComponent("private-notes.txt")
      try Data("Global fixture instruction".utf8).write(to: userNotes)
      try Data("Separate global instruction".utf8).write(to: codexHome.appendingPathComponent("AGENTS.md"))
      try Data("Global fixture memory".utf8).write(to: memories.appendingPathComponent("memory.txt"))
      try FileManager.default.createSymbolicLink(at: codexHome.appendingPathComponent("AGENTS.override.md"),
                                                 withDestinationURL: userNotes)
      try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("daymail-test-interpreter"),
                                                 withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
      let script = """
      #!/usr/bin/env daymail-test-interpreter
      root="${0%/*}"
      for global in "$CODEX_HOME/AGENTS.md" "$CODEX_HOME/AGENTS.override.md" "$CODEX_HOME/memories/memory.txt" "$root/private-notes.txt"; do
        if /bin/cat "$global" >/dev/null 2>&1; then exit 75; fi
      done
      case " $* " in
        *' exec --help '*) echo '--ephemeral --ignore-user-config --ignore-rules --output-schema --strict-config'; exit 0;;
        *' login status '*) echo '\(login)' >&2; exit 0;;
        *' features list '*) for f in shell_tool unified_exec apps plugins hooks browser_use computer_use multi_agent code_mode image_generation view_image; do echo "$f stable true"; done; exit 0;;
      esac
      /bin/pwd > "$root/cwd"
      /usr/bin/printf '%s\\n' "$@" > "$root/args"
      /usr/bin/env > "$root/environment"
      while [ "$1" != '--output-schema' ]; do shift; done
      /bin/cat "$2" > "$root/schema"
      /bin/cat > "$root/stdin"
      \(exec)
      """
      try script.write(to: binary, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    }
    func runner(timeout: TimeInterval = 2) -> CodexCLIAnalysis {
      let path = binary.path
      return CodexCLIAnalysis(locate: { path }, timeout: timeout, codexHome: codexHome)
    }
    func data(_ name: String) throws -> Data { try Data(contentsOf: directory.appendingPathComponent(name)) }
    func dispose() { try? FileManager.default.removeItem(at: directory) }
  }

  func testChatGPTStatusAndIsolatedChildReceiveExactSanitizedBytes() async throws {
    let fixture = try Fixture(), input = try request()
    defer { fixture.dispose() }
    let cli = fixture.runner()
    let status = await cli.status()
    XCTAssertEqual(status, .ready)
    XCTAssertThrowsError(try fixture.data("stdin"))
    let output = try await cli.respond(to: input, beforeDispatch: {})
    XCTAssertEqual(output, #"{"answer":"ok"}"#)
    XCTAssertEqual(try fixture.data("stdin"), input.stdin)
    XCTAssertEqual(try fixture.data("schema"), input.schema)
    let args = String(decoding: try fixture.data("args"), as: UTF8.self).split(whereSeparator: \.isNewline)
    XCTAssertEqual(args.last, "-")
    for value in ["--ephemeral", "--ignore-rules", "--ignore-user-config", "shell_tool", "view_image", "hooks", "web_search=\"disabled\"", "permissions.daymail.network.enabled=false"] {
      XCTAssertTrue(args.contains(Substring(value)), value)
    }
    XCTAssertFalse(args.contains { $0.contains("invoice") })
    let env = String(decoding: try fixture.data("environment"), as: UTF8.self)
    for forbidden in ["OPENAI_API_KEY=", "CODEX_API_KEY=", "OPENAI_BASE_URL=", "RUST_BACKTRACE="] {
      XCTAssertFalse(env.contains(forbidden))
    }
    let cwd = String(decoding: try fixture.data("cwd"), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let logPath = try XCTUnwrap(args.first(where: { $0.hasPrefix("log_dir=") }))
    XCTAssertTrue(env.split(whereSeparator: \.isNewline).contains(Substring("TMPDIR=" + logPath.dropFirst("log_dir=".count))))
    XCTAssertFalse(FileManager.default.fileExists(atPath: cwd))
  }

  func testKeyBasedLoginAndWithdrawnConsentPreventDispatch() async throws {
    let key = try Fixture(login: "Logged in using an API key - synthetic"), input = try request()
    defer { key.dispose() }
    let status = await key.runner().status()
    XCTAssertEqual(status, .authentication)
    do { _ = try await key.runner().respond(to: input, beforeDispatch: { XCTFail("No dispatch") }); XCTFail() }
    catch { XCTAssertEqual(error as? CodexCLIError, .authentication) }
    XCTAssertThrowsError(try key.data("stdin"))
    let allowed = try Fixture()
    defer { allowed.dispose() }
    do { _ = try await allowed.runner().respond(to: input, beforeDispatch: { throw CancellationError() }); XCTFail() }
    catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertThrowsError(try allowed.data("stdin"))
  }

  func testBoundedOutputQuotaTimeoutAndCancellation() async throws {
    let input = try request()
    for (script, expected) in [("echo not-json", CodexCLIError.invalidOutput),
                               ("/usr/bin/head -c 140000 /dev/zero", .invalidOutput),
                               ("echo 'usage_limit_reached' >&2; exit 1", .quota),
                               ("exec /bin/sleep 10", .timeout)] {
      let fixture = try Fixture(exec: script)
      defer { fixture.dispose() }
      do { _ = try await fixture.runner(timeout: expected == .timeout ? 0.12 : 2).respond(to: input, beforeDispatch: {}); XCTFail() }
      catch { XCTAssertEqual(error as? CodexCLIError, expected) }
    }
    let fixture = try Fixture(exec: "/bin/sleep 10 & echo $! > \"$root/child\"; wait")
    defer { fixture.dispose() }
    let work = Task { try await fixture.runner(timeout: 8).respond(to: input, beforeDispatch: {}) }
    var child: Int32?
    for _ in 0..<800 {
      if let data = try? fixture.data("child"),
         let pid = Int32(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
        child = pid
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    work.cancel()
    do { _ = try await work.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
    let pid = try XCTUnwrap(child)
    for _ in 0..<100 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(kill(pid, 0), -1, "The CLI's child process survived cancellation")
  }
}
