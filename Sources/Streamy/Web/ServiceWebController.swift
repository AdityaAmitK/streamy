import Observation
import WebKit

/// Owns one service's WKWebView. The web view is created on first use and kept alive,
/// so switching tabs never reloads a service or drops its session.
@MainActor
@Observable
final class ServiceWebController {
    /// Desktop Safari user agent so services do not block or downgrade the embedded view.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    let service: StreamingService

    private(set) var title: String
    private(set) var url: URL?
    private(set) var isLoading = false
    private(set) var estimatedProgress = 0.0
    private(set) var canGoBack = false
    private(set) var canGoForward = false

    @ObservationIgnored private var storedWebView: WKWebView?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private let delegate: ServiceWebDelegate

    init(service: StreamingService, route: @escaping @MainActor (RouteDecision, URL) -> Void) {
        self.service = service
        self.title = service.displayName
        self.delegate = ServiceWebDelegate(service: service, route: route)
    }

    /// The service's web view. Created with the home page on first access.
    var webView: WKWebView {
        if let storedWebView { return storedWebView }
        let webView = createWebView()
        webView.load(URLRequest(url: service.homeURL))
        return webView
    }

    /// The current page URL, or the home page before anything has loaded.
    var currentURL: URL {
        url ?? service.homeURL
    }

    /// Loads `url` in this service's view, creating the view if needed.
    func load(_ url: URL) {
        let webView = storedWebView ?? createWebView()
        webView.load(URLRequest(url: url))
    }

    func goBack() {
        storedWebView?.goBack()
    }

    func goForward() {
        storedWebView?.goForward()
    }

    func pauseMedia() {
        storedWebView?.pauseAllMediaPlayback()
    }

    func reload() {
        storedWebView?.reload()
    }

    private func createWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Self.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.isInspectable = true
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate

        observations = makeObservations(for: webView)
        storedWebView = webView
        syncState(from: webView)
        return webView
    }

    private func makeObservations(for webView: WKWebView) -> [NSKeyValueObservation] {
        [
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in self?.scheduleSync() },
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in self?.scheduleSync() },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in self?.scheduleSync() },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in self?.scheduleSync() },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in self?.scheduleSync() },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in self?.scheduleSync() },
        ]
    }

    /// KVO callbacks arrive off the main actor, so hop back before touching state.
    nonisolated private func scheduleSync() {
        Task { @MainActor [weak self] in
            guard let self, let webView = self.storedWebView else { return }
            self.syncState(from: webView)
        }
    }

    private func syncState(from webView: WKWebView) {
        if let pageTitle = webView.title, !pageTitle.isEmpty {
            title = pageTitle
        } else {
            title = service.displayName
        }
        url = webView.url
        isLoading = webView.isLoading
        estimatedProgress = webView.estimatedProgress
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }
}
