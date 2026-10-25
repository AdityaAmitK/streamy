import AppKit
import SwiftUI
import WebKit

/// Hosts a persistent player without letting ordinary app windows take each other's web views.
struct WebViewContainer: NSViewRepresentable {
    let webView: WKWebView
    var allowsWindowTransfer = false

    func makeNSView(context: Context) -> HostView {
        HostView(webView: webView, allowsWindowTransfer: allowsWindowTransfer)
    }

    func updateNSView(_ container: HostView, context: Context) {
        container.webView = webView
        container.allowsWindowTransfer = allowsWindowTransfer
        container.attachIfReady()
    }

    static func dismantleNSView(_ container: HostView, coordinator: ()) {
        // A retiring SwiftUI host must not reclaim a player moved to a watchalong window.
        container.retired = true
    }

    final class HostView: NSView {
        var webView: WKWebView {
            didSet {
                guard oldValue !== webView else { return }
                if oldValue.superview === self { oldValue.removeFromSuperview() }
                hasAttached = false
            }
        }
        private var hasAttached = false
        var allowsWindowTransfer: Bool
        var retired = false

        init(webView: WKWebView, allowsWindowTransfer: Bool) {
            self.webView = webView
            self.allowsWindowTransfer = allowsWindowTransfer
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attachIfReady() }
        override func layout() { super.layout(); attachIfReady() }
        override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); attachIfReady() }
        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            attachIfReady()
            if webView.superview === self { webView.needsDisplay = true }
        }

        func attachIfReady() {
            guard !retired, let window, bounds.width > 0, bounds.height > 0 else { return }
            if let previousWindow = webView.window, previousWindow !== window,
               previousWindow.isVisible, !allowsWindowTransfer { return }
            if webView.superview !== self {
                // Once another host takes the player, this host must never take it back.
                guard !hasAttached else { return }
                webView.autoresizingMask = [.width, .height]
                addSubview(webView)
                hasAttached = true
            }
            if webView.frame != bounds { webView.frame = bounds }
        }
    }
}
