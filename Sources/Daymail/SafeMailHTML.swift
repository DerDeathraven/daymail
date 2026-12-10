import SwiftUI
import WebKit

/// Only a script in the app's isolated content world can call this handler. Keeping it
/// separate avoids the retain cycle from the web view back through its content controller.
@MainActor
private final class MailHeightObserver: NSObject, WKScriptMessageHandler {
    var measured: ((String, CGFloat) -> Void)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let values = message.body as? [Any], values.count == 2,
              let id = values[0] as? String, let height = values[1] as? NSNumber,
              height.doubleValue.isFinite, height.doubleValue >= 0 else { return }
        measured?(id, CGFloat(height.doubleValue))
    }

    static let script = """
        (() => {
          const content = document.getElementById('daymail-message');
          if (!content) return;
          let lastHeight = -1;
          const measure = () => {
            const height = Math.ceil(content.getBoundingClientRect().height);
            if (height === lastHeight) return;
            lastHeight = height;
            window.webkit.messageHandlers.daymailHeight.postMessage([content.dataset.documentId, height]);
          };
          new ResizeObserver(measure).observe(content);
          measure();
        })();
        """
}

@MainActor
final class MailReadingWebView: WKWebView {
    var usesInternalScroll = false

    // Link and image context menus can ask the system to open or download a URL
    // outside the navigation delegate. Keep text and link copying available.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let copyItems = ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierCopyLink",
                         "WKMenuItemIdentifierCopyImage", "WKMenuItemIdentifierSelectAll"]
        for item in menu.items where !copyItems.contains(item.identifier?.rawValue ?? "") {
            menu.removeItem(item)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if !usesInternalScroll, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX), let enclosingScrollView {
            enclosingScrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// Mail HTML is untrusted. Install network blocking before the first document loads.
@MainActor
final class MailHTMLRenderer: NSObject, WKNavigationDelegate {
    let webView: MailReadingWebView
    var heightChanged: ((CGFloat) -> Void)?
    var loadingFailed: (() -> Void)?

    var remoteImagesFound: ((Bool) -> Void)?
    var quotedHistoryFound: ((Bool) -> Void)?
    var openLink: ((URL) -> Void)?
    private let imageResources: MailImageResources
    private var documentID: String?
    private var navigation: WKNavigation?
    private var initialNavigationPending = false

    init(imageConfiguration: URLSessionConfiguration = .ephemeral) {
        imageResources = MailImageResources(configuration: imageConfiguration)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.tabFocusesLinks = true
        config.setURLSchemeHandler(imageResources, forURLScheme: MailImageResources.scheme)
        config.mediaTypesRequiringUserActionForPlayback = .all

        let observer = MailHeightObserver()
        config.userContentController.add(observer, contentWorld: .defaultClient, name: "daymailHeight")
        config.userContentController.addUserScript(WKUserScript(source: MailHeightObserver.script,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))

        webView = MailReadingWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.setAccessibilityLabel("Formatted message")
        observer.measured = { [weak self] id, height in
            guard let self, documentID == id else { return }
            // Avoid making an enormous native view for unusually long or deeply spaced mail.
            webView.usesInternalScroll = height > 32_000
            heightChanged?(webView.usesInternalScroll ? 640 : max(1, height))
        }
    }

    private static let rules = Task { @MainActor in
        let definition = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
        return try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Daymail.BlockDirectNetwork.v2", encodedContentRuleList: definition
        )
    }

    func cancelDisplay() {
        documentID = nil
        navigation = nil
        initialNavigationPending = false
        webView.stopLoading()
        imageResources.reset()
        webView.alphaValue = 0
    }

    func display(_ html: String, style: MailVisualStyle = .original, inlineImages: [String: Data] = [:],
                 showsRemoteImages: Bool = false, hidesQuotedHistory: Bool = false) async throws {
        try Task.checkCancellation()
        if documentID != nil { cancelDisplay() }
        let id = UUID().uuidString.lowercased()
        documentID = id

        let preparation = Task.detached(priority: .userInitiated) {
            try MailHTMLPresentation.prepare(html, style: style, documentID: id, hidesQuotedHistory: hidesQuotedHistory)
        }
        let prepared = try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: { preparation.cancel() }
        let rules = try await Self.rules.value
        try Task.checkCancellation()
        guard documentID == id else { throw CancellationError() }
        guard let rules else { throw CocoaError(.featureUnsupported) }
        webView.configuration.userContentController.removeAllContentRuleLists()
        webView.configuration.userContentController.add(rules)
        imageResources.configure(id: id, sources: prepared.images, inlineImages: inlineImages, allowsRemote: showsRemoteImages)
        quotedHistoryFound?(prepared.didHideQuotedHistory)
        remoteImagesFound?(prepared.images.values.contains { $0.prefix(5).lowercased() == "http:" || $0.prefix(6).lowercased() == "https:" })
        let policy = "default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src daymail-image:; media-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'"
        let document = """
            <!doctype html><html><head><meta charset="utf-8"><meta http-equiv="x-dns-prefetch-control" content="off"><meta name="referrer" content="no-referrer"><meta http-equiv="Content-Security-Policy" content="\(policy)">
            <style>\(prepared.stylesheet)</style>
            </head><body style="margin:0"><main id="daymail-message" data-document-id="\(id)" style="display:flow-root">\(prepared.fragment)</main></body></html>
            """
        initialNavigationPending = true
        navigation = webView.loadHTMLString(document, baseURL: nil)
        guard navigation != nil else { throw CocoaError(.fileReadUnknown) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let initialDocument = initialNavigationPending && navigationAction.targetFrame?.isMainFrame == true
            && navigationAction.navigationType == .other && navigationAction.request.url?.absoluteString == "about:blank"
        if initialDocument { initialNavigationPending = false }
        decisionHandler(initialDocument ? .allow : .cancel)
        if navigationAction.navigationType == .linkActivated, navigationAction.sourceFrame.isMainFrame,
           documentID != nil, webView.alphaValue > 0, let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) {
            openLink?(url)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let navigation, navigation === self.navigation { webView.alphaValue = 1 }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if let navigation, navigation === self.navigation { loadingFailed?() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if let navigation, navigation === self.navigation { loadingFailed?() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if navigation != nil { loadingFailed?() }
    }
}

struct SafeMailHTML: NSViewRepresentable {
    let html: String
    let style: MailVisualStyle
    let inlineImages: [String: Data]
    let showsRemoteImages: Bool
    let remoteImagesFound: (Bool) -> Void
    let openLink: (URL) -> Void
    let heightChanged: (CGFloat) -> Void
    let failure: (String) -> Void
    var hidesQuotedHistory = false
    var quotedHistoryFound: (Bool) -> Void = { _ in }

    struct Request: Equatable {
        let html: String
        let style: MailVisualStyle
        let inlineImages: [String: Data]
        let showsRemoteImages: Bool
        let hidesQuotedHistory: Bool
    }

    @MainActor final class Coordinator {
        let renderer = MailHTMLRenderer()
        var task: Task<Void, Never>?
        var current: Request?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView { context.coordinator.renderer.webView }
    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.renderer.heightChanged = heightChanged
        coordinator.renderer.remoteImagesFound = remoteImagesFound
        coordinator.renderer.quotedHistoryFound = quotedHistoryFound
        coordinator.renderer.openLink = openLink
        let showFallback = { failure("The formatted view is unavailable. Showing plain text.") }
        coordinator.renderer.loadingFailed = showFallback
        let request = Request(html: html, style: style, inlineImages: inlineImages, showsRemoteImages: showsRemoteImages,
                              hidesQuotedHistory: hidesQuotedHistory)
        guard coordinator.current != request else { return }
        coordinator.current = request
        coordinator.task?.cancel()
        coordinator.renderer.cancelDisplay()
        coordinator.task = Task { @MainActor in
            do {
                try await coordinator.renderer.display(html, style: style, inlineImages: inlineImages, showsRemoteImages: showsRemoteImages,
                                                       hidesQuotedHistory: hidesQuotedHistory)
            }
            catch is CancellationError {}
            catch { if !Task.isCancelled { showFallback() } }
        }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.task?.cancel()
        coordinator.renderer.heightChanged = nil
        coordinator.renderer.loadingFailed = nil
        coordinator.renderer.remoteImagesFound = nil
        coordinator.renderer.quotedHistoryFound = nil
        coordinator.renderer.openLink = nil
        view.navigationDelegate = nil
        coordinator.renderer.cancelDisplay()
    }
}
