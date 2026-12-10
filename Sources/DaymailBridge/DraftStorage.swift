import CryptoKit
import Foundation
import MailStore

extension MailClient {
  /// Keep a private copy of chosen attachments throughout the lifetime of a draft.
  /// A later autosave can still resolve the copy after the original drive is ejected.
  func snapshot(_ draft: ComposeDraft) async throws -> ComposeDraft {
    guard UUID(uuidString: draft.id) != nil, UUID(uuidString: draft.accountID) != nil else {
      throw StoreError("Invalid draft or sending account.")
    }
    let root = directory.appending(path: "Attachments").appending(path: draft.accountID)
      .appending(path: "Composition").appending(path: draft.id)
    return try await Task.detached {
      var result = draft
      result.attachments = try draft.attachments.map { original in
        guard original.isFileURL else { throw StoreError("Choose an attachment on disk.") }
        if original.standardizedFileURL.path.hasPrefix(root.path + "/") { return original }
        let key = SHA256.hash(data: Data(original.standardizedFileURL.path.utf8)).map {
          String(format: "%02x", $0)
        }.joined()
        let base = root.appending(path: key)
        let destination = base.appending(path: original.lastPathComponent)
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) { return destination }
        let attrs = try original.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attrs.isRegularFile == true, let size = attrs.fileSize, size <= 32 * 1024 * 1024
        else { throw StoreError("Choose a regular file up to 32 MiB.") }
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        try Data(contentsOf: original, options: .mappedIfSafe).write(
          to: destination, options: .atomic)
        return destination
      }
      return result
    }.value
  }
}
