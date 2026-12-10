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

    private var documentID: String?
    private var navigation: WKNavigation?
    private var initialNavigationPending = false

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all

        let observer = MailHeightObserver()
        config.userContentController.add(observer, contentWorld: .defaultClient, name: "daymailHeight")
        config.userContentController.addUserScript(WKUserScript(source: MailHeightObserver.script,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))

        webView = MailReadingWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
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
        let definition = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        return try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Daymail.BlockEveryResource.v1", encodedContentRuleList: definition
        )
    }

    nonisolated static func presentation(_ html: String) throws -> String {
        try MailHTMLPresentation.fragment(html)
    }

    func cancelDisplay() {
        documentID = nil
        navigation = nil
        initialNavigationPending = false
        webView.stopLoading()
        webView.alphaValue = 0
    }

    func display(_ html: String) async throws {
        try Task.checkCancellation()
        if documentID != nil { cancelDisplay() }
        let id = UUID().uuidString
        documentID = id

        let fragment = try await Task.detached(priority: .userInitiated) { try Self.presentation(html) }.value
        let rules = try await Self.rules.value
        try Task.checkCancellation()
        guard documentID == id else { throw CancellationError() }
        guard let rules else { throw CocoaError(.featureUnsupported) }
        webView.configuration.userContentController.removeAllContentRuleLists()
        webView.configuration.userContentController.add(rules)
        let policy = "default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src 'none'; media-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'"
        let document = """
            <!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="\(policy)">
            <style>\(MailHTMLPresentation.stylesheet)</style>
            </head><body style="margin:0"><main id="daymail-message" data-document-id="\(id)" style="display:flow-root">\(fragment)</main></body></html>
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
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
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
    let heightChanged: (CGFloat) -> Void
    let failure: (String) -> Void

    @MainActor final class Coordinator {
        let renderer = MailHTMLRenderer()
        var task: Task<Void, Never>?
        var current: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView { context.coordinator.renderer.webView }
    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.renderer.heightChanged = heightChanged
        let showFallback = { failure("The formatted view is unavailable. Showing plain text.") }
        coordinator.renderer.loadingFailed = showFallback
        guard coordinator.current != html else { return }
        coordinator.current = html
        coordinator.task?.cancel()
        coordinator.renderer.cancelDisplay()
        coordinator.task = Task { @MainActor in
            do { try await coordinator.renderer.display(html) }
            catch is CancellationError {}
            catch { if !Task.isCancelled { showFallback() } }
        }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.task?.cancel()
        coordinator.renderer.heightChanged = nil
        coordinator.renderer.loadingFailed = nil
        view.navigationDelegate = nil
        coordinator.renderer.cancelDisplay()
    }
}
