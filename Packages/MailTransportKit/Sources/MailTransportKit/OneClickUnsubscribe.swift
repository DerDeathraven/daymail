import Darwin
import Foundation

public enum OneClickError: Error, LocalizedError {
    case unavailable, rejected, uncertain
    public var errorDescription: String? {
        switch self {
        case .unavailable: "The one-click unsubscribe service could not be reached safely."
        case .rejected: "The publisher did not accept the one-click request."
        case .uncertain: "The publisher may have received the unsubscribe request."
        }
    }
}

public enum OneClickUnsubscribe {
    /// Call with the URL returned by verifiedOneClickURL. macOS curl supplies TLS and system CA
    /// validation. Pin the validated numeric address, keep the hostname for TLS, disable proxies,
    /// credentials and curl configuration, and never follow a redirect or replay the POST.
    public static func submit(_ url: URL) async throws {
        guard let url = UnsubscribeParser.web(url.absoluteString), let host = url.host() else { throw OneClickError.unavailable }
        let address = try await Task.detached(priority: .utility) { try resolvePublicHost(host) }.value
        try Task.checkCancellation()
        let submission = CurlSubmission()
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) { try submission.run(url, host: host, address: address) }.value
        } onCancel: { submission.cancel() }
    }

    static func resolvePublicHost(_ host: String) throws -> String {
        var hints = addrinfo(), head: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC
        guard getaddrinfo(host, "443", &hints, &head) == 0, let head else { throw OneClickError.unavailable }
        defer { freeaddrinfo(head) }
        var current: UnsafeMutablePointer<addrinfo>? = head
        var first: String?
        while let record = current?.pointee {
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(record.ai_addr, record.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 else {
                throw OneClickError.unavailable
            }
            let numeric = String(decoding: name.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard isPublicAddress(numeric) else { throw OneClickError.unavailable }
            if first == nil { first = numeric }
            current = record.ai_next
        }
        guard let first else { throw OneClickError.unavailable }
        return first
    }

    static func isPublicAddress(_ address: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            let bytes = withUnsafeBytes(of: v4) { Array($0) }
            let a = bytes[0], b = bytes[1], c = bytes[2]
            return a != 0 && a != 10 && a != 127 && a < 224 && !(a == 100 && (64...127).contains(b)) &&
                !(a == 169 && b == 254) && !(a == 172 && (16...31).contains(b)) &&
                !(a == 192 && (b == 168 || (b == 0 && [0, 2].contains(c)) || (b == 88 && c == 99))) &&
                !(a == 198 && ([18, 19].contains(b) || (b == 51 && c == 100))) && !(a == 203 && b == 0 && c == 113)
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, address, &v6) == 1 else { return false }
        let b = withUnsafeBytes(of: v6) { Array($0) }
        guard b[0] & 0xE0 == 0x20 else { return false }
        // Exclude special-use, documentation and transition addresses, including Teredo and 6to4.
        return !([b[0], b[1]] == [0x20, 0x01] && (b[2] <= 1 || (b[2] == 0x0d && b[3] == 0xb8))) &&
            [b[0], b[1]] != [0x20, 0x02] && !(b[0] == 0x3f && b[1] == 0xff && b[2] & 0xf0 == 0)
    }

    static func arguments(host: String, address: String) -> [String] {
        let pinned = address.contains(":") ? "[\(address)]" : address
        return ["--disable", "--silent", "--globoff", "--proto", "=https", "--proxy", "", "--retry", "0",
                "--resolve", "\(host):443:\(pinned)", "--max-time", "25", "--connect-timeout", "10",
                "--max-filesize", "1048576", "--header", "Content-Type: application/x-www-form-urlencoded",
                "--data", "List-Unsubscribe=One-Click", "--output", "/dev/null", "--write-out", "%{response_code}",
                "--config", "-"]
    }
}

private final class CurlSubmission: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
            if let process, process.isRunning { process.terminate() }
        }
    }
    func run(_ url: URL, host: String, address: String) throws {
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        task.arguments = OneClickUnsubscribe.arguments(host: host, address: address)
        task.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        task.standardInput = input
        task.standardError = FileHandle.nullDevice
        task.standardOutput = output
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            do { try task.run() } catch { throw OneClickError.unavailable }
            process = task
        }
        defer { lock.withLock { process = nil } }
        // A tokenized URL belongs neither in a process listing nor in a config file on disk.
        let quoted = url.absoluteString.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        do {
            try input.fileHandleForWriting.write(contentsOf: Data("url = \"\(quoted)\"\n".utf8))
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            task.waitUntilExit()
            throw OneClickError.uncertain
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let data = try? output.fileHandleForReading.readToEnd(), let status = Int(String(decoding: data, as: UTF8.self))
        else { throw OneClickError.uncertain }
        guard (200..<300).contains(status) else { throw OneClickError.rejected }
    }
}
