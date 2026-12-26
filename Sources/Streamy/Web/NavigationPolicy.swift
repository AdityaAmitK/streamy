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
    static func isYouTubePage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    /// YouTube description and comment links often point at a same-site redirect.
    /// Only unwrap ordinary web destinations, never app schemes supplied in the query.
    static func youtubeDestination(_ url: URL) -> URL? {
        guard isYouTubePage(url),
              url.path == "/redirect",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let value = items.first(where: { $0.name == "q" || $0.name == "url" })?.value,
              let target = URL(string: value),
              let scheme = target.scheme?.lowercased(), ["http", "https"].contains(scheme),
              target.host != nil, target.user == nil, target.password == nil else { return nil }
        return target
    }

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
