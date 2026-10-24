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
    /// The primary video reported by the page script. `hasVideo` is false when none is detected.
    private(set) var video = VideoState()
    /// Zoom to Fill for this service, persisted per service.
    private(set) var fillsVideo: Bool

    @ObservationIgnored private var storedWebView: WKWebView?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private let delegate: ServiceWebDelegate
    @ObservationIgnored private let onPageChange: @MainActor (StreamingService, String, URL) -> Void
    @ObservationIgnored private let onVideoStart: @MainActor (StreamingService, VideoState) -> Void

    init(
        service: StreamingService,
        route: @escaping @MainActor (RouteDecision, URL) -> Void,
        onPageChange: @escaping @MainActor (StreamingService, String, URL) -> Void,
        onVideoStart: @escaping @MainActor (StreamingService, VideoState) -> Void
    ) {
        self.service = service
        self.onPageChange = onPageChange
        self.onVideoStart = onVideoStart
        self.title = service.displayName
        self.fillsVideo = UserDefaults.standard.bool(forKey: VideoPreferences.fillKey(for: service))
        self.delegate = ServiceWebDelegate(service: service, route: route)
    }

    /// Turns Zoom to Fill on or off for this service and applies it to the page.
    func setFillsVideo(_ enabled: Bool) {
        fillsVideo = enabled
        UserDefaults.standard.set(enabled, forKey: VideoPreferences.fillKey(for: service))
        applyVideoSettings()
    }

    /// Pushes the current fill, ambient and accent settings to the page script. Safe to call before the page loads.
    func applyVideoSettings() {
        guard let storedWebView else { return }
        let accent = VideoAccent.hex(for: service)
        let config = "{\"fill\":\(fillsVideo),\"ambient\":\(VideoPreferences.ambientGlow),\"accent\":\"\(accent)\"}"
        storedWebView.evaluateJavaScript(
            "window.__streamyVideo&&window.__streamyVideo.configure(\(config))",
            in: nil,
            in: .defaultClient,
            completionHandler: nil
        )
    }

    /// Handles a message from the page script. Called on the main actor by `VideoMessageProxy`.
    func receiveVideo(_ message: VideoMessage) {
        switch message {
        case .ready:
            applyVideoSettings()
        case .state(let state):
            let previous = video
            video = state
            // Resuming after a pause keeps the same video, so only a new video or a new frame size counts.
            let isNewVideo = !previous.hasVideo || previous.videoWidth != state.videoWidth || previous.videoHeight != state.videoHeight
            if state.hasVideo, state.playing, isNewVideo {
                onVideoStart(service, state)
            }
        }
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
        configuration.userContentController.addUserScript(VideoScript.userScript())
        configuration.userContentController.add(VideoMessageProxy(target: self), contentWorld: .defaultClient, name: VideoScript.messageName)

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
        if let url = webView.url { onPageChange(service, title, url) }
    }
}
