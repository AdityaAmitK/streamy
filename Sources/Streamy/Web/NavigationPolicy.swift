import AppKit

/// Where a link should go, relative to the service that was showing it.
enum RouteDecision: Equatable, Sendable {
    /// Keep it in the current service's web view.
    case stay
    /// Open it in another supported service's tab.
    case switchTo(StreamingService)
    /// Hand it to the user's browser.
    case external
}

/// Pure routing rules, kept out of the views and the delegate so they are easy to follow.
enum NavigationPolicy {
    static func decide(for url: URL, current: StreamingService) -> RouteDecision {
        guard let scheme = url.scheme?.lowercased() else { return .external }
        guard scheme == "http" || scheme == "https" else {
            // Internal WebKit schemes stay in the view; app links such as mailto: or intent: go out.
            return ["about", "blob", "data"].contains(scheme) ? .stay : .external
        }
        guard let host = url.host?.lowercased() else { return .external }
        if current.owns(host: host) { return .stay }
        if let other = StreamingService.allCases.first(where: { $0 != current && $0.owns(host: host) }) {
            return .switchTo(other)
        }
        return .external
    }
}

@MainActor
enum ExternalLinks {
    static func openInDefaultBrowser(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    static func openInSafari(_ url: URL) {
        guard let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
            openInDefaultBrowser(url)
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: safari, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }
}
