import SwiftUI
import WebKit

/// TMDB supplies its watch page, not provider deep links. Keep that chooser in Streamy,
/// and hand the real provider URL to the corresponding persistent source session.
struct CatalogWatchGuide: View {
    let url: URL
    let store: WebViewStore
    let onOpen: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Choose where to watch").font(.headline)
                    Text("Select a provider link to open its title in Streamy.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(); Button("Open in browser") { ExternalLinks.openInDefaultBrowser(url) }; Button("Done") { dismiss() }
            }.padding(16)
            Divider()
            GuideWebView(url: url, store: store, onOpen: onOpen, onError: { error = $0 })
            if let error { Text(error).font(.callout).foregroundStyle(.secondary).padding(12) }
        }.frame(minWidth: 700, idealWidth: 850, minHeight: 550, idealHeight: 680)
    }
}

private struct GuideWebView: NSViewRepresentable {
    let url: URL
    let store: WebViewStore
    let onOpen: () -> Void
    let onError: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.customUserAgent = ServiceWebController.userAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }
    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.parent = self }
    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: GuideWebView
        init(parent: GuideWebView) { self.parent = parent }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard action.targetFrame?.isMainFrame ?? true, let url = action.request.url else { decisionHandler(.allow); return }
            if let host = url.host, ["http", "https"].contains(url.scheme ?? ""), let service = parent.store.services.first(where: { $0.owns(host: host) }) {
                decisionHandler(.cancel)
                parent.store.open(url, in: service)
                parent.onOpen()
                return
            }
            if ["http", "https", "about"].contains(url.scheme ?? "") { decisionHandler(.allow) }
            else { decisionHandler(.cancel); parent.onError("This link requires a provider app. Choose the website link or use Find in source.") }
        }
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
            if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                parent.onError("The provider guide is unavailable. Close it and use Find in a source, or open the guide in your browser.")
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url, ["http", "https"].contains(url.scheme ?? "") { webView.load(URLRequest(url: url)) }
            return nil
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { parent.onError("The provider guide could not load. Use Find in source, or try again later.") }
        }
    }
}
