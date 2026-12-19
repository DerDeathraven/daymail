import AppKit
import Darwin
import Foundation
import Security

/// Each side verifies the peer's audit token against the designated requirement and
/// installed bundle path of the expected app. This also supports an ad-hoc signed pair.
enum AlertSocket {
    static let maxCommandBytes = 256 * 1024
    // A worker reply may carry the bounded MIME body and its embedded images.
    static let maxPreviewBytes = 96 * 1024 * 1024
    static func path(worker: Bool) -> String {
        MailAlertService.socketDirectory.appendingPathComponent(worker ? "preview.sock" : "service.sock").path
    }
    static let unavailable = AlertServiceError("Daymail’s notification service is unavailable. Reopen Daymail and check Background Mail in Settings.")

    static func verifyDirectory() throws {
        let path = MailAlertService.socketDirectory.path
        if mkdir(path, 0o700) != 0 && errno != EEXIST { throw unavailable }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw unavailable }
    }

    static func makeSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw unavailable }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    static func configure(_ fd: Int32, timeout: Int) {
        var setting: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &setting, socklen_t(MemoryLayout.size(ofValue: setting)))
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit)))
    }

    static func withAddress<T>(worker: Bool, _ action: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path(worker: worker).utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw unavailable }
        withUnsafeMutableBytes(of: &addr.sun_path) { storage in
            bytes.withUnsafeBytes { source in storage.copyMemory(from: source) }
        }
        let length = socklen_t(MemoryLayout.size(ofValue: addr))
        addr.sun_len = UInt8(length)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { action($0, length) }
        }
    }

    static func verifyPeer(_ fd: Int32, allowedBundles: [URL]) throws {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { throw unavailable }
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else { throw unavailable }
        let attributes = [kSecGuestAttributeAudit as String: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
        var liveCode: SecCode?, staticCode: SecStaticCode?, livePath: CFURL?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &liveCode) == errSecSuccess, let liveCode,
              SecCodeCopyStaticCode(liveCode, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyPath(staticCode, [], &livePath) == errSecSuccess, let livePath else { throw unavailable }
        let actualPath = (livePath as URL).resolvingSymlinksInPath().standardizedFileURL.path
        for url in allowedBundles {
            guard let executable = Bundle(url: url)?.executableURL else { continue }
            let paths = [url, executable].map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
            guard paths.contains(actualPath) else { continue }
            var expected: SecStaticCode?, requirement: SecRequirement?
            if SecStaticCodeCreateWithPath(url as CFURL, [], &expected) == errSecSuccess, let expected,
               SecCodeCopyDesignatedRequirement(expected, [], &requirement) == errSecSuccess, let requirement,
               SecCodeCheckValidity(liveCode, [], requirement) == errSecSuccess { return }
        }
        throw unavailable
    }

    // One length-prefixed JSON request and response per connection.
    static func write<T: Encodable>(_ value: T, to fd: Int32, limit: Int = maxCommandBytes) throws {
        let body = try JSONEncoder().encode(value)
        guard body.count <= limit else { throw unavailable }
        var length = UInt32(body.count).bigEndian
        var bytes = withUnsafeBytes(of: &length) { Data($0) }
        bytes.append(body)
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let sent = Darwin.send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw unavailable }
                offset += sent
            }
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from fd: Int32, limit: Int = maxCommandBytes) throws -> T {
        func data(count: Int) throws -> Data {
            var bytes = Data(count: count)
            try bytes.withUnsafeMutableBytes { buffer in
                var offset = 0
                while offset < count {
                    let received = Darwin.recv(fd, buffer.baseAddress!.advanced(by: offset), count - offset, 0)
                    if received < 0 && errno == EINTR { continue }
                    guard received > 0 else { throw unavailable }
                    offset += received
                }
            }
            return bytes
        }
        let header = try data(count: 4)
        let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard size > 0, size <= limit else { throw unavailable }
        return try JSONDecoder().decode(type, from: data(count: size))
    }

    static func connect(worker: Bool, timeout: Int) throws -> Int32 {
        try verifyDirectory()
        let fd = try makeSocket()
        do {
            configure(fd, timeout: timeout)
            guard try withAddress(worker: worker, { Darwin.connect(fd, $0, $1) }) == 0 else { throw unavailable }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func peerPID(_ fd: Int32) -> pid_t? {
        var uid: uid_t = 0, gid: gid_t = 0, pid: pid_t = 0
        var size = socklen_t(MemoryLayout.size(ofValue: pid))
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }

    static func exchange(_ command: AlertServiceCommand, worker: Bool) throws -> AlertServiceReply {
        let needsUser: Bool
        switch command {
        case .authorize, .preflight: needsUser = true
        default: needsUser = false
        }
        let fd = try connect(worker: worker, timeout: needsUser || worker ? 120 : 8)
        defer { Darwin.close(fd) }
        try verifyPeer(fd, allowedBundles: [MailAlertService.helperApplication])
        try write(command, to: fd)
        let reply = try read(AlertServiceReply.self, from: fd, limit: worker ? maxPreviewBytes : maxCommandBytes)
        if let message = reply.error { throw AlertServiceError(message) }
        return reply
    }
}

extension MailAlertService {
    /// Retire the helper inside the bundle that Sparkle is about to replace.
    /// Keep its login registration and leave other installations and stores alone.
    @MainActor public static func stopForAppUpdate() {
        guard !isolated, let fd = try? AlertSocket.connect(worker: false, timeout: 1) else { return }
        defer { Darwin.close(fd) }
        guard (try? AlertSocket.verifyPeer(fd, allowedBundles: [helperApplication])) != nil,
              let pid = AlertSocket.peerPID(fd), let service = NSRunningApplication(processIdentifier: pid),
              service.bundleIdentifier == id else { return }
        service.terminate()
    }

    /// Older installations don't watch the foreground claim. Only consider the
    /// helper actually listening for this store. Never exchange mail across bundles.
    public static func otherInstallationService(requireWorker: Bool) async -> NSRunningApplication? {
        await Task.detached { () -> NSRunningApplication? in
            guard let fd = try? AlertSocket.connect(worker: false, timeout: 1) else { return nil }
            defer { Darwin.close(fd) }
            guard let pid = AlertSocket.peerPID(fd), let service = NSRunningApplication(processIdentifier: pid),
                  service.bundleIdentifier == id,
                  let bundle = service.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
                  bundle.path != helperApplication.resolvingSymlinksInPath().standardizedFileURL.path,
                  bundle.path.hasSuffix("/Contents/Library/LoginItems/DaymailMailService.app") else { return nil }
            if requireWorker {
                // Rebuilding can replace the supervisor on disk. Verify the live
                // worker that owns this library and require its exact parent.
                guard let worker = try? AlertSocket.connect(worker: true, timeout: 1) else { return nil }
                defer { Darwin.close(worker) }
                var info = proc_bsdshortinfo()
                let length = Int32(MemoryLayout.size(ofValue: info))
                guard let child = AlertSocket.peerPID(worker),
                      (try? AlertSocket.verifyPeer(worker, allowedBundles: [bundle])) != nil,
                      proc_pidinfo(child, PROC_PIDT_SHORTBSDINFO, 0, &info, length) == length,
                      info.pbsi_ppid == pid else { return nil }
            } else {
                guard (try? AlertSocket.verifyPeer(fd, allowedBundles: [bundle])) != nil else { return nil }
            }
            return service
        }.value
    }
}

public enum AlertServiceListener {
    /// Run once in the helper. The accept loop stays off the AppKit main actor.
    public static func start(worker: Bool = false, handle: @escaping @Sendable (AlertServiceCommand) async -> AlertServiceReply) throws {
        try AlertSocket.verifyDirectory()
        let fd = try AlertSocket.makeSocket()
        // launchd may overlap with an older installed instance while updating. Only the
        // process holding the listener lease may replace the socket left by a dead peer.
        let leaseDirectory = MailAlertService.socketDirectory.appendingPathComponent(worker ? "worker" : "service")
        guard let lease = try AlertStoreLease.acquire(in: leaseDirectory) else {
            Darwin.close(fd)
            throw AlertSocket.unavailable
        }
        _ = unlink(AlertSocket.path(worker: worker))
        guard try AlertSocket.withAddress(worker: worker, { Darwin.bind(fd, $0, $1) }) == 0,
              listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw AlertSocket.unavailable
        }
        Thread.detachNewThread {
            defer { Darwin.close(fd) }
            withExtendedLifetime(lease) {
                while true {
                    let client = accept(fd, nil, nil)
                    if client == -1 && errno == EINTR { continue }
                    guard client >= 0 else { return }
                    _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                    Task.detached {
                        defer { Darwin.close(client) }
                        AlertSocket.configure(client, timeout: 8)
                        do {
                            let allowed = worker ? [MailAlertService.helperApplication] :
                                [MailAlertService.containingApplication, MailAlertService.helperApplication]
                            try AlertSocket.verifyPeer(client, allowedBundles: allowed)
                            let cmd = try AlertSocket.read(AlertServiceCommand.self, from: client)
                            try AlertSocket.write(await handle(cmd), to: client,
                                                  limit: worker ? AlertSocket.maxPreviewBytes : AlertSocket.maxCommandBytes)
                        } catch { /* An incomplete or unverifiable connection has no side effects. */ }
                    }
                }
            }
        }
    }
}
