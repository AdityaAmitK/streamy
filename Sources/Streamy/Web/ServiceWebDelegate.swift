import AppKit
import WebKit

/// Navigation and UI delegate for one service's web view.
/// Routing decisions other than "stay" are passed to `route`, which the store handles.
@MainActor
final class ServiceWebDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    var onFailure: (@MainActor (Error) -> Void)?
    var onTermination: (@MainActor () -> Void)?
    var onFinish: (@MainActor () -> Void)?
    var onNavigation: (@MainActor () -> Void)?
    private let service: StreamingService
    private let route: @MainActor (RouteDecision, URL) -> Void

    init(service: StreamingService, route: @escaping @MainActor (RouteDecision, URL) -> Void) {
        self.service = service
        self.route = route
        super.init()
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.targetFrame?.isMainFrame ?? true,
              let requested = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        // YouTube also uses scripted top-level navigations for outbound clicks.
        // Leave form submissions, history, sign-in redirects and embedded players alone.
        let destination = NavigationPolicy.youtubeDestination(requested)
        let url = destination ?? requested
        let decision = NavigationPolicy.decide(for: url, current: service)
        let youtubeScript = service == .youtube && navigationAction.navigationType == .other
            && navigationAction.sourceFrame.isMainFrame
            && navigationAction.request.httpMethod == "GET"
            && ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && (destination != nil || webView.url.map(NavigationPolicy.isYouTubePage) == true)
        guard navigationAction.navigationType == .linkActivated || youtubeScript else {
            decisionHandler(.allow)
            return
        }
        if decision == .stay {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            route(decision, url)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        onNavigation?()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish?() }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { reportFailure(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { reportFailure(error) }
    private func reportFailure(_ error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        onFailure?(error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onTermination?() }

    // MARK: WKUIDelegate

    /// Handles window.open and target=_blank. Opens same-service links in this view and
    /// never creates a second window.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let requested = navigationAction.request.url,
              requested.absoluteString != "about:blank" else {
            return nil
        }

        let url = NavigationPolicy.youtubeDestination(requested) ?? requested
        let decision = NavigationPolicy.decide(for: url, current: service)
        if decision == .stay {
            webView.load(navigationAction.request)
        } else {
            route(decision, url)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }
}
