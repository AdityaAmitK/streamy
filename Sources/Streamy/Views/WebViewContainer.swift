import AppKit
import SwiftUI
import WebKit

/// Hosts a persistent player without letting ordinary app windows take each other's web views.
struct WebViewContainer: NSViewRepresentable {
    /// Posted (object: the web view) when a player leaves Streamy's full-screen window and its original host is gone.
    static let webViewReturned = Notification.Name("StreamyWebViewReturned")
    let webView: WKWebView
    var allowsWindowTransfer = false
    /// Builds the right-click menu. Receives the link under the pointer, or nil for the page itself.
    var contextMenu: ((PageLink?) -> NSMenu)? = nil

    /// A link the user right-clicked in the page, with the title and artwork shown beside it.
    struct PageLink {
        let url: URL
        let title: String
        let artwork: URL?
    }

    /// Finds the link at a viewport point, crossing open shadow roots. A card's thumbnail link usually has no text,
    /// so the title and artwork come from any link on the page to the same target.
    static let linkAtPointScript = #"""
    let element = document.elementFromPoint(x, y);
    while (element?.shadowRoot) {
      const inner = element.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === element) break;
      element = inner;
    }
    for (; element; element = element.parentElement || element.getRootNode?.().host || null)
      if ((element instanceof HTMLAnchorElement || element instanceof HTMLAreaElement) && element.href) break;
    if (!element || !/^https?:/.test(element.href)) return null;
    const key = href => { try { const u = new URL(href); return u.origin + u.pathname + '?' + (u.searchParams.get('v') || ''); } catch (_) { return href; } };
    const target = key(element.href);
    const peers = [element, ...Array.from(document.querySelectorAll('a[href]')).filter(a => a !== element && key(a.href) === target)];
    const clean = text => (text || '').replace(/\s+/g, ' ').trim().slice(0, 200);
    // A thumbnail link can hold a hover-preview player, whose controls ("Tap to unmute…") are text too, so a
    // text-only link (the title) is trusted before any link that wraps media.
    const longest = links => links.map(a => clean(a.textContent)).filter(text => text.length > 2).sort((a, b) => b.length - a.length)[0];
    const media = 'img, picture, video, iframe, [class*="player"]';
    const title = peers.map(a => clean(a.getAttribute('title'))).find(Boolean) || longest(peers.filter(a => !a.querySelector(media)))
      || peers.map(a => clean(a.getAttribute('aria-label'))).find(Boolean) || longest(peers) || '';
    const image = peers.flatMap(a => Array.from(a.querySelectorAll('img'))).find(img => /^https:/.test(img.currentSrc || img.src || ''));
    return { url: element.href, title, artwork: image ? (image.currentSrc || image.src) : null };
    """#

    func makeNSView(context: Context) -> HostView {
        HostView(webView: webView, allowsWindowTransfer: allowsWindowTransfer, contextMenu: contextMenu)
    }

    func updateNSView(_ container: HostView, context: Context) {
        container.webView = webView
        container.allowsWindowTransfer = allowsWindowTransfer
        container.contextMenu = contextMenu
        container.attachIfReady()
    }

    static func dismantleNSView(_ container: HostView, coordinator: ()) {
        // A retiring SwiftUI host must not reclaim a player moved to a watchalong window.
        container.retired = true
        container.fullscreenObservation?.invalidate()
        if let monitor = container.eventMonitor { NSEvent.removeMonitor(monitor); container.eventMonitor = nil }
        if let token = container.returnObserver { NotificationCenter.default.removeObserver(token); container.returnObserver = nil }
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
        var contextMenu: ((PageLink?) -> NSMenu)?
        var eventMonitor: Any?
        /// The right-click waiting for its page lookup; a newer click or any page/window change discards it.
        private var pendingMenu: UUID?
        var returnObserver: NSObjectProtocol?

        init(webView: WKWebView, allowsWindowTransfer: Bool, contextMenu: ((PageLink?) -> NSMenu)?) {
            self.webView = webView
            self.allowsWindowTransfer = allowsWindowTransfer
            self.contextMenu = contextMenu
            super.init(frame: .zero)
            observeFullscreen()
            // Posted synchronously on the main thread by `ServiceWebController.exitDisplayFullscreen`.
            returnObserver = NotificationCenter.default.addObserver(forName: WebViewContainer.webViewReturned, object: nil, queue: nil) { [weak self] note in
                let returned = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, !self.retired, returned == ObjectIdentifier(self.webView) else { return }
                    self.hasAttached = false
                    self.attachIfReady()
                }
            }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                guard let self, self.contextMenu != nil,
                      event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                      let window = event.window, window === self.webView.window,
                      let hit = window.contentView?.hitTest(event.locationInWindow),
                      hit === self.webView || hit.isDescendant(of: self.webView) else { return event }
                self.showContextMenu(at: self.webView.convert(event.locationInWindow, from: nil), in: window)
                return nil
            }
        }

        /// Asks the page what is under the pointer, then shows the menu there. The menu is dropped if, meanwhile,
        /// another right-click arrived, the page navigated, or the player moved to another window or host.
        private func showContextMenu(at point: NSPoint, in window: NSWindow) {
            let webView = self.webView
            let token = UUID()
            pendingMenu = token
            let pageURL = webView.url
            let scale = max(0.01, webView.pageZoom * webView.magnification)
            let y = webView.isFlipped ? point.y : webView.bounds.height - point.y
            webView.callAsyncJavaScript(WebViewContainer.linkAtPointScript, arguments: ["x": point.x / scale, "y": y / scale],
                                        in: nil, in: .defaultClient) { [weak self, weak webView, weak window] result in
                guard let self, let webView, let window, self.pendingMenu == token else { return }
                self.pendingMenu = nil
                guard !self.retired, self.webView === webView, webView.window === window, window.isVisible,
                      webView.url == pageURL, let contextMenu = self.contextMenu else { return }
                var link: PageLink?
                if case .success(let value) = result, let info = value as? [String: Any],
                   let string = info["url"] as? String, let url = URL(string: string) {
                    let artwork = (info["artwork"] as? String).flatMap(URL.init(string:))
                    link = PageLink(url: url, title: info["title"] as? String ?? "", artwork: artwork)
                }
                contextMenu(link).popUp(positioning: nil, at: point, in: webView)
            }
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
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if webView.superview !== self {
                // Once another host takes the player, this host must never take it back.
                guard !hasAttached else {
                    CATransaction.commit()
                    return
                }
                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.frame = bounds
                webView.autoresizingMask = [.width, .height]
                addSubview(webView)
                hasAttached = true
            } else if webView.frame != bounds {
                webView.frame = bounds
            }
            CATransaction.commit()
        }
    }
}
