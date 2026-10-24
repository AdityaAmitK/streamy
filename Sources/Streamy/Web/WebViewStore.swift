import AppKit
import Observation
import WebKit

/// Holds one persistent web view controller per streaming service and tracks which one is shown.
/// Views read state from here; they should not own web views or routing logic.
@MainActor
@Observable
final class WebViewStore {
    private(set) var selectedService: StreamingService = .netflix
    private(set) var showsWatchlist = false
    private(set) var showsHome = false
    let recents = RecentsStore()

    @ObservationIgnored private var controllers: [StreamingService: ServiceWebController] = [:]

    init() {
        for service in StreamingService.allCases {
            controllers[service] = ServiceWebController(service: service, route: { [weak self] decision, url in
                self?.handleRoute(decision, url: url)
            }, onPageChange: { [weak self] service, title, url in
                self?.recents.record(service: service, title: title, url: url)
            }, onVideoStart: { [weak self] service, _ in
                self?.handleVideoStart(service)
            })
        }
    }

    var selectedController: ServiceWebController {
        controller(for: selectedService)
    }

    func controller(for service: StreamingService) -> ServiceWebController {
        guard let controller = controllers[service] else {
            preconditionFailure("No controller registered for \(service)")
        }
        return controller
    }

    /// The service's persistent web view, created on first access.
    func webView(for service: StreamingService) -> WKWebView {
        controller(for: service).webView
    }

    // MARK: Selection

    func select(_ service: StreamingService) {
        selectedService = service
        showsWatchlist = false
        showsHome = false
    }

    func showWatchlist() {
        showsWatchlist = true
        showsHome = false
    }

    func showHome() {
        showsWatchlist = false
        showsHome = true
    }

    func show(_ section: AppSection) {
        switch section {
        case .home: showHome()
        case .service(let service): select(service)
        case .watchlist: showWatchlist()
        }
    }

    /// Restores the last-selected service from persisted storage.
    func restoreSelection(from rawValue: String) {
        guard let service = StreamingService(rawValue: rawValue) else { return }
        select(service)
    }

    /// Switches to `service` and loads `url` in its view.
    func open(_ url: URL, in service: StreamingService) {
        controller(for: service).load(url)
        select(service)
    }

    // MARK: Navigation commands for the selected service

    /// ⌘W: pause the current service and return to Home; on Home or Watchlist, close the window.
    func closeCurrent() {
        if showsHome || showsWatchlist {
            NSApp.keyWindow?.performClose(nil)
        } else {
            selectedController.pauseMedia()
            showHome()
        }
    }

    func goBack() {
        guard !showsWatchlist else { return }
        selectedController.goBack()
    }

    func goForward() {
        guard !showsWatchlist else { return }
        selectedController.goForward()
    }

    func reload() {
        guard !showsWatchlist else { return }
        selectedController.reload()
    }

    func openCurrentInSafari() {
        ExternalLinks.openInSafari(selectedController.currentURL)
    }

    func copyCurrentLink() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(selectedController.currentURL.absoluteString, forType: .string)
    }

    /// Saves the selected service's current page to the watchlist. Returns `false` if it was already saved.
    @discardableResult
    func addCurrentPageToWatchlist(_ favorites: FavoritesStore) -> Bool {
        guard !showsWatchlist else { return false }
        let controller = selectedController
        return favorites.add(title: controller.title, service: controller.service, url: controller.currentURL)
    }

    // MARK: Video

    /// The selected service's video, or nil on Home and Watchlist.
    var activeVideo: VideoState? {
        showsHome || showsWatchlist ? nil : selectedController.video
    }

    func setFillsVideo(_ enabled: Bool) {
        selectedController.setFillsVideo(enabled)
    }

    func setAmbientGlow(_ enabled: Bool) {
        VideoPreferences.ambientGlow = enabled
        for service in StreamingService.allCases {
            controller(for: service).applyVideoSettings()
        }
    }

    /// Resizes the window to the selected service's video. Does nothing when no video or in full screen.
    func fitWindowToVideo() {
        guard let video = activeVideo, !video.inFullscreen, let aspectRatio = video.aspectRatio else { return }
        WindowFitter.fit(webView: selectedController.webView, aspectRatio: aspectRatio)
    }

    private func handleVideoStart(_ service: StreamingService) {
        guard VideoPreferences.autoFitWindow, service == selectedService else { return }
        fitWindowToVideo()
    }

    // MARK: Routing

    private func handleRoute(_ decision: RouteDecision, url: URL) {
        switch decision {
        case .stay:
            break
        case .switchTo(let service):
            open(url, in: service)
        case .external:
            ExternalLinks.openInDefaultBrowser(url)
        }
    }
}
