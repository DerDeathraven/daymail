import CryptoKit
import Darwin
import Foundation
import MailStore

/// Owner-only Unix socket. The adapter never learns a database path or mailbox credentials.
final class DotListener: Sendable {
  let endpoint: String
  private let source: any DispatchSourceRead

  static func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  init(directory: URL, handle: @escaping @Sendable (Data) async -> Data) throws {
    let name = String(Self.digest(directory.standardizedFileURL.path).prefix(24))
    let root = "/private/tmp/daymail-\(getuid())"
    if mkdir(root, 0o700) != 0 && errno != EEXIST { throw DotError.unavailable }
    var info = stat()
    guard lstat(root, &info) == 0, info.st_uid == getuid(),
          info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw DotError.unavailable }
    let path = root + "/" + name + ".sock"
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw DotError.unavailable }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    // Only the active foreground store lease holder may own this endpoint.
    unlink(path)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t($0.pointee.sa_len)) }
    }
    guard bound == 0, listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
      Darwin.close(fd)
      throw DotError.unavailable
    }
    endpoint = name
    let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "Daymail.privateFeed"))
    let slots = DispatchSemaphore(value: 4)
    listener.setEventHandler {
      let client = accept(fd, nil, nil)
      guard client >= 0 else { return }
      _ = fcntl(client, F_SETFD, FD_CLOEXEC)
      guard slots.wait(timeout: .now()) == .success else { Darwin.close(client); return }
      DispatchQueue.global(qos: .utility).async {
        guard let input = Self.read(client) else { Darwin.close(client); slots.signal(); return }
        Task {
          let response = await handle(input)
          DispatchQueue.global(qos: .utility).async {
            defer { Darwin.close(client); slots.signal() }
            response.withUnsafeBytes { bytes in
              var offset = 0
              while offset < bytes.count {
                let sent = Darwin.send(client, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                guard sent > 0 else { return }
                offset += sent
              }
            }
          }
        }
      }
    }
    listener.setCancelHandler { Darwin.close(fd) }
    source = listener
    listener.resume()
  }

  deinit {
    source.cancel()
    unlink("/private/tmp/daymail-\(getuid())/" + endpoint + ".sock")
  }

  private static func read(_ fd: Int32) -> Data? {
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), fcntl(fd, F_SETFL, 0) == 0 else { return nil }
    var yes: Int32 = 1
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var bytes = [UInt8](repeating: 0, count: 4096)
    var data = Data()
    let deadline = ContinuousClock.now + .seconds(4)
    while data.count <= 32768 && ContinuousClock.now < deadline {
      let count = Darwin.recv(fd, &bytes, bytes.count, 0)
      guard count >= 0 else { return nil }
      if count == 0 { return data }
      data.append(contentsOf: bytes.prefix(count))
    }
    return nil
  }
}
