import CryptoKit
import Foundation
import MLX
@preconcurrency import MLXLLM
@preconcurrency import MLXLMCommon
import Metal

/// Files are fetched only during an explicit installation. Inference uses a directory configuration.
actor EmbeddedModel: LocalInference {
  static let revision = "50d427756c6b1b2fe0c0a10f67fbda1fc8e82c1b"
  static let repository = "mlx-community/Qwen3-4B-Instruct-2507-4bit"
  private static let files: [(String, Int, String)] = [
    ("config.json", 938, "ce8b8eccd1cdf6d8a30767f58e8ff858dd15eab5"),
    ("tokenizer_config.json", 5440, "474bbcd82077828bdec32b8dbc1826cdff2a792a"),
    ("chat_template.jinja", 4040, "a18870ad4ba26ac6c43758fc506c1bb6ff206bb4"),
    ("special_tokens_map.json", 613, "ac23c0aaa2434523c494330aeb79c58395378103"),
    ("generation_config.json", 238, "432531a002c181a19de338313d2375e9d7494d7e"),
    (
      "tokenizer.json", 11_422_654,
      "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"
    ),
    (
      "model.safetensors", 2_263_022_417,
      "2a73c6c248601ab904e035548abd8e6abb65ea27dcb5f342fb0a8910eb44173f"
    ),
  ]
  let directory: URL
  private var container: ModelContainer?
  private let memory = MemoryPressureMonitor()
  nonisolated var memoryUnderPressure: Bool { memory.isUnderPressure }
  private var installing = false
  private var generating = false
  private var waiting: [(Bool, CheckedContinuation<Void, Never>)] = []
  init(directory: URL) {
    self.directory = directory.appendingPathComponent(Self.revision, isDirectory: true)
  }
  func installed() -> Bool {
    guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("verified").path)
    else { return false }
    return Self.files.allSatisfy { name, size, _ in
      (try? directory.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]).fileSize)
        == size
    }
  }
  func install() async throws {
    if installed() { return }
    guard !installing else { throw IntelligenceError.busy }
    installing = true
    defer { installing = false }
    let manager = FileManager.default
    let staging = directory.deletingLastPathComponent().appendingPathComponent(
      "download-" + UUID().uuidString)
    try manager.createDirectory(
      at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: staging) }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    for (name, size, digest) in Self.files {
      try Task.checkCancellation()
      let url = URL(
        string: "https://huggingface.co/\(Self.repository)/resolve/\(Self.revision)/\(name)")!
      let (temporary, response) = try await session.download(from: url)
      guard (response as? HTTPURLResponse)?.statusCode == 200,
        (try temporary.resourceValues(forKeys: [.fileSizeKey])).fileSize == size
      else { throw IntelligenceError.integrity }
      if digest.count == 64 {
        let file = try FileHandle(forReadingFrom: temporary)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
          try Task.checkCancellation()
          hash.update(data: data)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
          throw IntelligenceError.integrity
        }
      } else {
        // The pinned repository uses Git blob object IDs for its small configuration files.
        let blob = Data("blob \(size)\u{0}".utf8) + (try Data(contentsOf: temporary))
        guard Insecure.SHA1.hash(data: blob).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw IntelligenceError.integrity }
      }
      try manager.moveItem(at: temporary, to: staging.appendingPathComponent(name))
    }
    try Data(Self.revision.utf8).write(to: staging.appendingPathComponent("verified"))
    if manager.fileExists(atPath: directory.path) {
      _ = try manager.replaceItemAt(directory, withItemAt: staging)
    } else {
      try manager.moveItem(at: staging, to: directory)
    }
  }
  func remove() throws {
    guard !installing, !generating else { throw IntelligenceError.busy }
    container = nil
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
  }
  private func acquire(interactive: Bool) async {
    if !generating {
      generating = true
      return
    }
    await withCheckedContinuation { waiting.append((interactive, $0)) }
  }
  private func release() {
    if waiting.isEmpty {
      generating = false
      return
    }
    waiting.remove(at: waiting.firstIndex(where: { $0.0 }) ?? 0).1.resume()
  }
  func generate(instructions: String, input: String, interactive: Bool) async throws -> String {
    await acquire(interactive: interactive)
    defer { release() }
    try Task.checkCancellation()
    if memory.isUnderPressure && !interactive {
      container = nil
      throw IntelligenceError.memoryPressure
    }
    guard installed(), MTLCreateSystemDefaultDevice() != nil else {
      throw IntelligenceError.unavailable
    }
    if container == nil {
      GPU.set(cacheLimit: 32 * 1024 * 1024)
      container = try await LLMModelFactory.shared.loadContainer(
        configuration: ModelConfiguration(directory: directory))
    }
    guard let container else { throw IntelligenceError.unavailable }
    let session = ChatSession(
      container, instructions: instructions,
      generateParameters: GenerateParameters(maxTokens: 700, maxKVSize: 8192, temperature: 0))
    return try await session.respond(to: input)
  }
}

/// Dispatch delivers memory pressure flags on its source queue. Capture them synchronously
/// so inference scheduling can consult their latest value without querying the source later.
private final class MemoryPressureMonitor: @unchecked Sendable {
  private let source = DispatchSource.makeMemoryPressureSource(eventMask: [
    .normal, .warning, .critical,
  ])
  private let lock = NSLock()
  private var pressured = false
  var isUnderPressure: Bool { lock.withLock { pressured } }
  init() {
    source.setEventHandler { [weak self] in
      guard let self else { return }
      let flag = !source.data.intersection([.warning, .critical]).isEmpty
      lock.withLock { pressured = flag }
    }
    source.resume()
  }
  deinit { source.cancel() }
}
