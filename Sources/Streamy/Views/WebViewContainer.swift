import AppKit
import SwiftUI
import WebKit

/// Hosts an existing WKWebView inside SwiftUI. The web view is moved into the new container
/// when the view is recreated; it is never copied or rebuilt.
struct WebViewContainer: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(webView, to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if webView.superview !== container {
            attach(webView, to: container)
        }
    }

    private func attach(_ webView: WKWebView, to container: NSView) {
        // addSubview detaches the view from any previous superview.
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }
}
