import UIKit
import WebKit

/// Shows one HTML message in a transparent webview, in a window of its own
/// above the app's, so presenting never depends on (or disturbs) the app's
/// view-controller stack.
@MainActor
final class InAppPresenter: NSObject, WKNavigationDelegate {
    var onAction: ((InAppAction) -> Void)?
    /// A plain link in the message HTML, not a `data-pg-action` button.
    var onLink: ((URL) -> Void)?
    /// Rendering failed (no window scene, load error, never became ready). The
    /// manager closes the message so the queue does not stall behind it.
    var onFailed: (() -> Void)?
    /// The page died after the user had seen it, so it closes without a retry.
    var onGone: (() -> Void)?
    /// The message is visible: the moment an impression is real.
    var onVisible: (() -> Void)?

    private var window: UIWindow?
    private var webView: WKWebView?
    private var visible = false
    private var readyTimeout: Task<Void, Never>?

    var isPresenting: Bool { window != nil }

    func present(html: String, language: String?) {
        hide(animated: false)
        guard let scene = Self.activeScene() else {
            NSLog("[Payghaam] in-app: no foreground window scene to present in")
            onFailed?()
            return
        }

        let config = WKWebViewConfiguration()
        // No cookies, storage or cache shared with anything else in the app.
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(WeakScriptHandler(self), name: "payghaam")
        config.allowsInlineMediaPlayback = true

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.navigationDelegate = self
        if #available(iOS 16.4, *) { web.isInspectable = false }

        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        web.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: controller.view.topAnchor),
            web.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor),
        ])

        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.backgroundColor = .clear
        window.rootViewController = controller
        window.alpha = 0
        window.isHidden = false
        self.window = window
        self.webView = web
        visible = false

        let nonce = InAppHTML.newNonce()
        web.loadHTMLString(InAppHTML.prepare(html, language: language, nonce: nonce), baseURL: nil)

        readyTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled, !self.visible, self.window != nil else { return }
            NSLog("[Payghaam] in-app: message did not become ready in time")
            self.onFailed?()
        }
    }

    func hide(animated: Bool = true) {
        readyTimeout?.cancel()
        readyTimeout = nil
        guard let window else { return }
        let web = webView
        self.window = nil
        self.webView = nil
        visible = false
        let finish = {
            web?.configuration.userContentController.removeScriptMessageHandler(forName: "payghaam")
            web?.navigationDelegate = nil
            window.isHidden = true
        }
        if animated {
            UIView.animate(withDuration: 0.18, animations: { window.alpha = 0 }, completion: { _ in finish() })
        } else {
            finish()
        }
    }

    fileprivate func received(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }
        guard let action = InAppAction(dict) else {
            // The bridge accepts only the actions it defines.
            NSLog("[Payghaam] in-app: ignored bridge message \(dict["action"] ?? "?")")
            return
        }
        if action == .ready {
            reveal()
            return
        }
        onAction?(action)
    }

    private func reveal() {
        guard !visible, let window else { return }
        visible = true
        readyTimeout?.cancel()
        UIView.animate(withDuration: 0.2) { window.alpha = 1 }
        onVisible?()
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url
        // The document we loaded with loadHTMLString is about:blank. Nothing else
        // ever loads in this webview: links leave the app, everything else stops.
        if navigationAction.navigationType == .other, url == nil || url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        // Any scheme an app could handle (https, myapp://) leaves; the ones that
        // would run or read something in place never do.
        if navigationAction.navigationType == .linkActivated, let url,
           let scheme = url.scheme?.lowercased(), !["javascript", "data", "file", "about", "blob"].contains(scheme) {
            onLink?(url)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Normally the bridge's "ready" arrives first; this covers a document
        // whose script did not run, so the message still shows.
        reveal()
    }

    // WebKit kills the content process under memory pressure, leaving a blank,
    // transparent window over the app that swallows every tap.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        NSLog("[Payghaam] in-app: web content process terminated")
        let seen = visible
        hide()
        if seen { onGone?() } else { onFailed?() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        NSLog("[Payghaam] in-app: load failed: \(error.localizedDescription)")
        onFailed?()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        NSLog("[Payghaam] in-app: load failed: \(error.localizedDescription)")
        onFailed?()
    }

    private static func activeScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first { $0.activationState == .foregroundInactive }
    }
}

/// WKUserContentController retains its handlers; holding the presenter weakly
/// lets it, and the window it owns, go away when the message closes.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: InAppPresenter?
    init(_ target: InAppPresenter) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        Task { @MainActor [weak target] in target?.received(body) }
    }
}
