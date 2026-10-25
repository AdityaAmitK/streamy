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
        container.fullscreenObservation?.invalidate()
    }

    final class HostView: NSView {
        var webView: WKWebView {
            didSet {
                guard oldValue !== webView else { return }
                if oldValue.fullscreenState == .notInFullscreen, oldValue.superview === self { oldValue.removeFromSuperview() }
                hasAttached = false
                observeFullscreen()
            }
        }
        private var hasAttached = false
        var fullscreenObservation: NSKeyValueObservation?
        var allowsWindowTransfer: Bool
        var retired = false

        init(webView: WKWebView, allowsWindowTransfer: Bool) {
            self.webView = webView
            self.allowsWindowTransfer = allowsWindowTransfer
            super.init(frame: .zero)
            observeFullscreen()
        }
        required init?(coder: NSCoder) { nil }

        private func observeFullscreen() {
            fullscreenObservation?.invalidate()
            fullscreenObservation = webView.observe(\.fullscreenState, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.retired, self.webView.fullscreenState == .notInFullscreen else { return }
                    self.hasAttached = false
                    self.needsLayout = true
                    self.attachIfReady()
                }
            }
        }

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attachIfReady() }
        override func layout() { super.layout(); attachIfReady() }
        override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); attachIfReady() }
        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            attachIfReady()
            if webView.fullscreenState == .notInFullscreen, webView.superview === self { webView.needsDisplay = true }
        }

        func attachIfReady() {
            // WebKit owns placement and sizing from entry through exit. Its documented
            // fullscreen presentation moves the WKWebView out and leaves a placeholder.
            guard !retired, webView.fullscreenState == .notInFullscreen,
                  let window, bounds.width > 0, bounds.height > 0 else { return }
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
