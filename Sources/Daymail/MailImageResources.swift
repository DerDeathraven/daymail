import Foundation
import Darwin
import ImageIO
import Synchronization
import WebKit

/// WebKit sees only document-local image identifiers. A sender URL is fetched by the
/// native loader only while the owner has enabled remote images for this message.
@MainActor
final class MailImageResources: NSObject, WKURLSchemeHandler {
    static let scheme = "daymail-image"

    private var documentID: String?
    private var sources: [String: String] = [:]
    private var inlineImages: [String: Data] = [:]
    private var allowsRemote = false
    private var pending: [any WKURLSchemeTask] = []
    private var active: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var transferBudget = ImageTransferBudget()
    private var remainingRequests = 128
    private var remainingPixels = 64_000_000
    private var remainingBytes = 32 * 1024 * 1024
    // A renderer belongs to one reader card. Only remote URLs can be shared across its styles.
    private var remoteCache: [String: MailImage] = [:]
    private var cachedBytes = 0
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
    }

    func configure(id: String, sources: [String: String], inlineImages: [String: Data], allowsRemote: Bool) {
        transferBudget = ImageTransferBudget()
        remainingRequests = 128
        remainingPixels = 64_000_000
        remainingBytes = 32 * 1024 * 1024
        self.documentID = id
        self.sources = sources
        self.inlineImages = inlineImages
        self.allowsRemote = allowsRemote
    }

    func reset() {
        documentID = nil
        sources.removeAll()
        inlineImages.removeAll()
        allowsRemote = false
        pending.removeAll()
        for work in active.values { work.cancel() }
        active.removeAll()
    }

    deinit { session.invalidateAndCancel() }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host == documentID,
              let source = sources[url.lastPathComponent],
              allowsRemote || !MailImageNetworkPolicy.isWebImage(source) else {
            task.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        guard remainingRequests > 0 else {
            task.didFailWithError(URLError(.dataLengthExceedsMaximum))
            return
        }
        remainingRequests -= 1
        pending.append(task)
        startPending()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        let key = ObjectIdentifier(task)
        pending.removeAll { ObjectIdentifier($0) == key }
        active.removeValue(forKey: key)?.cancel()
        startPending()
    }

    private func startPending() {
        while active.count < 4, !pending.isEmpty {
            let task = pending.removeFirst()
            guard let url = task.request.url, let source = sources[url.lastPathComponent] else {
                task.didFailWithError(URLError(.resourceUnavailable))
                continue
            }
            let key = ObjectIdentifier(task)
            let inline = inlineImages
            let budget = transferBudget
            let remote = MailImageNetworkPolicy.isWebImage(source)
            let cached = remote ? remoteCache[source] : nil
            active[key] = Task { [weak self, session] in
                do {
                    let image: MailImage
                    if let cached { image = cached }
                    else { image = try await MailImage.load(source, inline: inline, session: session, budget: budget) }
                    try Task.checkCancellation()
                    guard let self, documentID == url.host else { throw CancellationError() }
                    guard image.pixels <= remainingPixels, image.bytes.count <= remainingBytes else {
                        throw URLError(.dataLengthExceedsMaximum)
                    }
                    remainingPixels -= image.pixels
                    remainingBytes -= image.bytes.count
                    if remote, remoteCache[source] == nil, remoteCache.count < 64,
                       image.bytes.count <= 4 * 1024 * 1024 - cachedBytes {
                        remoteCache[source] = image
                        cachedBytes += image.bytes.count
                    }
                    task.didReceive(URLResponse(url: url, mimeType: image.mimeType,
                                               expectedContentLength: image.bytes.count, textEncodingName: nil))
                    task.didReceive(image.bytes)
                    task.didFinish()
                } catch {
                    if !Task.isCancelled { task.didFailWithError(error) }
                }
                self?.active.removeValue(forKey: key)
                self?.startPending()
            }
        }
    }
}

private struct MailImage {
    let bytes: Data
    let mimeType: String
    let pixels: Int
    static let byteLimit = 12 * 1024 * 1024
    // ImageIO identifies the bytes directly. MIME tag lookup through Launch Services can be unavailable.
    private static let rasterMIMETypes = [
        "public.png": "image/png", "public.jpeg": "image/jpeg", "com.compuserve.gif": "image/gif",
        "org.webmproject.webp": "image/webp", "public.avif": "image/avif", "public.heic": "image/heic",
        "public.heif": "image/heif", "com.microsoft.bmp": "image/bmp", "public.tiff": "image/tiff"
    ]

    @concurrent static func load(_ source: String, inline: [String: Data], session: URLSession,
                                 budget: ImageTransferBudget) async throws -> MailImage {
        try Task.checkCancellation()
        let bytes: Data
        if source.prefix(4).lowercased() == "cid:" {
            let id = String(source.dropFirst(4)).removingPercentEncoding
            guard let id, let data = inline[id] else { throw URLError(.resourceUnavailable) }
            bytes = data
        } else if source.prefix(5).lowercased() == "data:" {
            guard let comma = source.firstIndex(of: ","),
                  source[..<comma].lowercased().hasSuffix(";base64"),
                  let data = Data(base64Encoded: String(source[source.index(after: comma)...])) else {
                throw URLError(.cannotDecodeContentData)
            }
            bytes = data
        } else {
            guard MailImageNetworkPolicy.isWebImage(source), let url = URL(string: source) else {
                throw URLError(.unsupportedURL)
            }
            bytes = try await download(url, session: session, budget: budget)
        }

        guard bytes.count <= byteLimit,
              let image = CGImageSourceCreateWithData(bytes as CFData, nil),
              let identifier = CGImageSourceGetType(image) as String?,
              let mime = rasterMIMETypes[identifier] else {
            throw URLError(.cannotDecodeContentData)
        }
        let frameCount = CGImageSourceGetCount(image)
        guard (1...256).contains(frameCount) else { throw URLError(.dataLengthExceedsMaximum) }
        var pixels = 0
        for index in 0..<frameCount {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(image, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= (32_000_000 - pixels) / height else {
                throw URLError(.cannotDecodeContentData)
            }
            pixels += width * height
        }
        return MailImage(bytes: bytes, mimeType: mime, pixels: pixels)
    }

    private static func download(_ url: URL, session: URLSession, budget: ImageTransferBudget) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        guard budget.beginRequest() else { throw URLError(.dataLengthExceedsMaximum) }
        let current = Mutex<URLSessionDataTask?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = MailImageNetworkPolicy(budget: budget, continuation: continuation)
                current.withLock {
                    $0 = task
                    task.resume()
                    if Task.isCancelled { task.cancel() }
                }
            }
        } onCancel: { current.withLock { $0?.cancel() } }
    }
}

private final class ImageTransferBudget: Sendable {
    private let requests = Mutex(128)
    private let bytes = Mutex(32 * 1024 * 1024)

    func beginRequest() -> Bool {
        guard bytes.withLock({ $0 > 0 }) else { return false }
        return requests.withLock { remaining in
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }

    func consume(_ count: Int) -> Bool {
        bytes.withLock { remaining in
            guard count <= remaining else { remaining = 0; return false }
            remaining -= count
            return true
        }
    }
}

// Each task has its own delegate. URLSession serializes its response, data and completion callbacks.
private final class MailImageNetworkPolicy: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let budget: ImageTransferBudget
    let continuation: CheckedContinuation<Data, any Error>
    private var bytes = Data()
    private var rejection: URLError?

    init(budget: ImageTransferBudget, continuation: CheckedContinuation<Data, any Error>) {
        self.budget = budget
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              response.expectedContentLength <= MailImage.byteLimit else {
            rejection = URLError(.badServerResponse)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard rejection == nil else { return }
        guard budget.consume(data.count), data.count <= MailImage.byteLimit - bytes.count else {
            rejection = URLError(.dataLengthExceedsMaximum)
            dataTask.cancel()
            return
        }
        bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error = rejection ?? error { continuation.resume(throwing: error) }
        else { continuation.resume(returning: bytes) }
    }

    static func isWebImage(_ source: String) -> Bool {
        guard let url = URL(string: source), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        return permitsHost(host)
    }

    private static func permitsHost(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        guard !name.contains("%"), name != "localhost", !name.hasSuffix(".localhost"), !name.hasSuffix(".local"),
              name != "home.arpa", !name.hasSuffix(".home.arpa"), !name.hasSuffix(".internal") else { return false }
        var v4 = in_addr()
        // inet_aton also recognizes the historical integer, octal and hexadecimal IPv4 spellings.
        if inet_aton(name, &v4) == 1 {
            let bits = UInt32(bigEndian: v4.s_addr)
            let a = bits >> 24, b = (bits >> 16) & 255, c = (bits >> 8) & 255
            switch (a, b, c) {
            case (0, _, _), (10, _, _), (127, _, _), (224...255, _, _),
                 (100, 64...127, _), (169, 254, _), (172, 16...31, _), (192, 168, _),
                 (192, 0, 0), (192, 0, 2), (192, 88, 99), (198, 18...19, _),
                 (198, 51, 100), (203, 0, 113):
                return false
            default:
                return true
            }
        }
        if name.contains(":") {
            var v6 = in6_addr()
            guard inet_pton(AF_INET6, name, &v6) == 1 else { return false }
            return withUnsafeBytes(of: &v6) { bytes in
                // Global unicast only. Exclude documentation and transition prefixes.
                bytes[0] & 0xE0 == 0x20 && !(bytes[0] == 0x20 && bytes[1] == 0x02)
                    && !(bytes[0] == 0x20 && bytes[1] == 0x01 &&
                        ((bytes[2] == 0 && bytes[3] == 0) || (bytes[2] == 0x0d && bytes[3] == 0xb8)))
            }
        }
        return name.contains(".")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, Self.isWebImage(url.absoluteString), budget.beginRequest() else {
            completionHandler(nil)
            return
        }
        var redirected = URLRequest(url: url)
        redirected.setValue("image/*", forHTTPHeaderField: "Accept")
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}
