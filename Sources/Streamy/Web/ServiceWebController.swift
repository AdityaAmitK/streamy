import Observation
import WebKit

/// Owns one service's WKWebView. The web view is created on first use and kept alive,
/// so switching tabs never reloads a service or drops its session.
@MainActor
@Observable
final class ServiceWebController {
    /// Desktop identity for site compatibility; this does not grant Safari DRM or quality capabilities.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    let service: StreamingService

    private(set) var title: String
    private(set) var url: URL?
    private(set) var isLoading = false
    /// False until the first page has shown something; drives the "Opening…" state.
    private(set) var hasPainted = false
    private(set) var estimatedProgress = 0.0
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    /// The primary video reported by the page script. `hasVideo` is false when none is detected.
    /// Changes every second during playback; views that only need capabilities read `abilities`.
    private(set) var video = VideoState() {
        didSet {
            let next = PlaybackAbilities(video)
            if next != abilities { abilities = next }
            updateWatching()
        }
    }
    /// What the video allows, changing only when a capability does (menus and window chrome read this).
    private(set) var abilities = PlaybackAbilities()
    /// True while a title is being watched. It survives ad breaks, paused video, player element swaps,
    /// and brief metadata gaps, so viewing mode (and the sidebar) does not flicker.
    private(set) var isWatching = false
    /// The user turned viewing mode off for the title being watched; cleared when watching ends.
    private(set) var viewingDismissed = false
    @ObservationIgnored private var watchPage: URL?
    @ObservationIgnored private var watchExit: (deadline: Date, task: Task<Void, Never>)?
    private(set) var fullscreenState: WKWebView.FullscreenState = .notInFullscreen
    var onPresentationChange: (() -> Void)?
    var presentationWindow: NSWindow? { storedWebView?.window }
    var fullscreenTransitioning: Bool { fullscreenState == .enteringFullscreen || fullscreenState == .exitingFullscreen }
    /// Zoom to Fill for this service, persisted per service.
    private(set) var fillsVideo: Bool

    private(set) var playbackIssue: String?
    private(set) var isRecovering = false
    private(set) var commandMessage: String?
    private(set) var isSuspended = false
    private(set) var lastUsed = Date()
    @ObservationIgnored private var restoredSession: SourceSession?
    @ObservationIgnored private var recoverySession: SourceSession?
    @ObservationIgnored private var pendingLivePause = false
    @ObservationIgnored private var bufferingTask: Task<Void, Never>?
    @ObservationIgnored private var retryURL: URL?
    @ObservationIgnored private var pendingSearch: String?
    @ObservationIgnored private var frames: [String: WKFrameInfo] = [:]
    @ObservationIgnored private var activeFrame: WKFrameInfo?
    @ObservationIgnored private var activeFrameID: String?
    @ObservationIgnored private var pageArtwork: URL?
    @ObservationIgnored private var pendingResume: (url: URL, position: Double, duration: Double, deadline: Date, play: Bool)?
    @ObservationIgnored private var restoreURL: URL?
    @ObservationIgnored private var storedWebView: WKWebView?
    @ObservationIgnored private var sonySetup: Task<Bool, Never>?
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private let delegate: ServiceWebDelegate
    @ObservationIgnored private let onPageChange: @MainActor (StreamingService, String, URL) -> Void
    @ObservationIgnored private let onVideoUpdate: @MainActor (StreamingService, VideoState) -> Void

    init(
        service: StreamingService,
        route: @escaping @MainActor (RouteDecision, URL) -> Void,
        onPageChange: @escaping @MainActor (StreamingService, String, URL) -> Void,
        onVideoUpdate: @escaping @MainActor (StreamingService, VideoState) -> Void
    ) {
        self.service = service
        self.onPageChange = onPageChange
        self.onVideoUpdate = onVideoUpdate
        self.title = service.displayName
        self.fillsVideo = UserDefaults.standard.object(forKey: VideoPreferences.fillKey(for: service)) as? Bool ?? true
        self.delegate = ServiceWebDelegate(service: service, route: route)
        self.delegate.onFinish = { [weak self] in
            self?.isRecovering = false
            self?.applySearchTerm()
        }
        self.delegate.onFailure = { [weak self] error in self?.navigationFailed(error) }
        self.delegate.onTermination = { [weak self] in
            guard let self else { return }
            self.bufferingTask?.cancel(); self.bufferingTask = nil
            self.isLoading = false; self.isRecovering = false
            self.playbackIssue = "The player stopped unexpectedly. Retry to reopen this title and restore its saved position."
            self.retryURL = self.currentURL
            self.frames.removeAll(); self.activeFrame = nil; self.activeFrameID = nil
            self.video = VideoState()
            self.onVideoUpdate(self.service, self.video)
        }
        self.delegate.onNavigation = { [weak self] in
            guard let self else { return }
            self.frames.removeAll(); self.activeFrame = nil; self.activeFrameID = nil
            self.bufferingTask?.cancel(); self.bufferingTask = nil; self.playbackIssue = nil
            self.pageArtwork = nil; self.video = VideoState()
            self.onVideoUpdate(self.service, self.video)
        }
    }

    func dismissViewing() { viewingDismissed = true }

    private func updateWatching() {
        let url = video.pageURL ?? currentURL
        let page = PlaybackHistory.normalizedURL(url, service: service)
        let playerURL = service.isPlayerURL(url)
        // Enter only for real playback: a long or live title, playing, on its player page or filling most of the page,
        // so browse-page trailers and hero previews keep the sidebar.
        if video.playing, !video.ended, service.isViewingPage(url, video: video), playerURL || video.coverage >= 0.5 {
            setWatchingExit(after: nil)
            if watchPage != page { viewingDismissed = false; watchPage = page }
            if !isWatching { isWatching = true }
            return
        }
        guard isWatching else { return }
        if video.hasVideo, !video.ended, page == watchPage { setWatchingExit(after: nil); return }
        // Left the title or lost its video: wait long enough for an autoplaying next episode on a player page.
        setWatchingExit(after: playerURL ? 8 : 1.5)
    }

    private func setWatchingExit(after seconds: Double?) {
        guard let seconds else { watchExit?.task.cancel(); watchExit = nil; return }
        let deadline = Date().addingTimeInterval(seconds)
        if let watchExit, watchExit.deadline <= deadline { return }
        watchExit?.task.cancel()
        watchExit = (deadline, Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.watchExit = nil
            self.watchPage = nil
            self.viewingDismissed = false
            self.isWatching = false
        })
    }

    /// Shows only the video, filling the page, for the mini-player.
    var isolatesVideo = false {
        didSet {
            guard isolatesVideo != oldValue else { return }
            applyVideoSettings()
            // Re-apply once the window has finished resizing, when players often re-lay themselves out.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                if let self, self.isolatesVideo { self.applyVideoSettings() }
            }
        }
    }

    /// Turns Zoom to Fill on or off for this service and applies it to the page.
    func setFillsVideo(_ enabled: Bool) {
        fillsVideo = enabled
        UserDefaults.standard.set(enabled, forKey: VideoPreferences.fillKey(for: service))
        applyVideoSettings()
    }

    /// Pushes the current fill and activity settings to the page script. Safe to call before the page loads.
    func applyVideoSettings() {
        configureVideo(in: nil)
        for (id, frame) in frames where !frame.isMainFrame { configureVideo(in: frame, id: id) }
    }

    private func configureVideo(in frame: WKFrameInfo?, id: String? = nil) {
        guard let storedWebView else { return }
        // Only the frame with the active video isolates; its parent pages pin that frame element.
        let activeChild = activeFrame?.isMainFrame == false ? activeFrameID : nil
        let isActive = frame == nil || frame?.isMainFrame == true ? activeChild == nil : id != nil && id == activeChild
        let settings: [String: Any] = [
            "active": !isSuspended, "fill": fillsVideo, "inlineFill": service == .fancode,
            "isolate": (isolatesVideo || fillsDisplay) && isActive, "isolateFill": fillsDisplay && fillsVideo,
            "isolatePlayer": fillsDisplay,
        ]
        storedWebView.callAsyncJavaScript("window.__streamyVideo?.configure(config);",
                                         arguments: ["config": settings], in: frame, in: .defaultClient, completionHandler: nil)
    }

    /// Handles a message from the page script. Called on the main actor by `VideoMessageProxy`.
    func receiveVideo(_ message: VideoMessage, frame: WKFrameInfo) {
        switch message {
        case .ready:
            configureVideo(in: frame)
        case .state(var state):
            state.inFullscreen = state.inFullscreen || fullscreenState != .notInFullscreen || fillsDisplay
            if frames.count >= 32, frames[state.frameID] == nil,
               let stale = frames.keys.first(where: { $0 != activeFrameID }) { frames.removeValue(forKey: stale) }
            frames[state.frameID] = frame
            if frame.isMainFrame { pageArtwork = state.artwork }
            else {
                state.pageURL = currentURL
                state.pageTitle = title
                state.artwork = pageArtwork ?? state.artwork
            }
            if state.hasVideo {
                if video.hasVideo, activeFrameID != state.frameID {
                    if video.playing && !state.playing { return }
                    if video.playing == state.playing && video.area > state.area { return }
                }
                let frameChanged = activeFrameID != state.frameID
                activeFrame = frame
                activeFrameID = state.frameID
                if frameChanged && (isolatesVideo || fillsDisplay) { applyVideoSettings() }
            } else if video.hasVideo && activeFrameID != state.frameID { return }
            video = state
            updatePlaybackHealth(state)
            if !isAwaitingResume, state.errorCode == nil, state.hasVideo, service.isViewingPage(state.pageURL ?? currentURL, video: state),
               state.isLive || state.duration > 30 {
                recoverySession = SourceSession(service: service, url: state.pageURL ?? currentURL,
                                                title: state.pageTitle.isEmpty ? title : state.pageTitle,
                                                position: state.isLive ? nil : state.position, duration: state.isLive ? nil : state.duration,
                                                isLive: state.isLive, wasPlaying: state.playing)
            }
            if pendingLivePause, state.isLive {
                pendingLivePause = false
                command("pause")
            }
            if let pending = pendingResume, Date() > pending.deadline {
                pendingResume = nil
                commandMessage = "The service did not expose the saved episode in time. Resume using its player controls."
            }
            onVideoUpdate(service, state)
            if let pending = pendingResume, !isSuspended, state.hasVideo, !state.isLive, state.duration > 0,
               PlaybackHistory.normalizedURL(state.pageURL ?? currentURL, service: service) == pending.url,
               abs(state.duration - pending.duration) < max(5, pending.duration * 0.02) {
                pendingResume = nil
                // Keep a provider-restored position when it is ahead of our local history.
                if state.position + 5 < pending.position, pending.position < state.duration - 5 {
                    command("position", value: pending.position)
                }
                command(pending.play ? "play" : "pause")
            }
        }
    }

    /// The service's web view. Created with the home page on first access.
    var webView: WKWebView {
        if let storedWebView { return storedWebView }
        let webView = createWebView()
        if let restoredSession { prepareRestore(restoredSession, play: false); self.restoredSession = nil }
        loadPage(restoreURL ?? service.homeURL, in: webView)
        return webView
    }

    /// The current page URL, or the home page before anything has loaded.
    var currentURL: URL {
        url ?? restoreURL ?? service.homeURL
    }

    /// Loads `url` in this service's view, creating the view if needed.
    func load(_ url: URL) {
        pendingResume = nil
        pendingLivePause = false
        restoredSession = nil
        pendingSearch = nil
        playbackIssue = nil
        retryURL = nil
        isRecovering = false
        bufferingTask?.cancel(); bufferingTask = nil
        video = VideoState()
        commandMessage = nil
        let webView = storedWebView ?? createWebView()
        loadPage(url, in: webView)
    }

    private func loadPage(_ url: URL, in webView: WKWebView) {
        loadGeneration += 1
        let generation = loadGeneration
        guard service == .sonyliv, let sonySetup else {
            webView.load(URLRequest(url: url))
            return
        }
        Task { @MainActor [weak self, weak webView] in
            let ready = await sonySetup.value
            guard let self, let webView, self.loadGeneration == generation else { return }
            if !ready { self.commandMessage = "Sony LIV ad filtering could not be initialized." }
            webView.load(URLRequest(url: url))
        }
    }

    func searchTitle(_ query: String) {
        load(service.searchURL(for: query))
        pendingSearch = query
    }

    private func applySearchTerm() {
        guard let query = pendingSearch, let webView = storedWebView,
              service.owns(host: webView.url?.host ?? "") else { return }
        pendingSearch = nil
        webView.callAsyncJavaScript(#"""
        return await new Promise(resolve => {
          let finished = false;
          let observer;
          const complete = value => { if (finished) return; finished = true; observer?.disconnect(); clearTimeout(timeout); resolve(value); };
          const fill = () => {
            const field = [...document.querySelectorAll('input[type="search"], input[placeholder*="search" i], input[aria-label*="search" i]')].find(input => input.getBoundingClientRect().width > 0);
            if (!field) return;
            if (field.value !== query) {
              Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(field, query);
              field.dispatchEvent(new Event('input', { bubbles: true }));
              field.dispatchEvent(new Event('change', { bubbles: true }));
              if (field.form) field.form.requestSubmit();
            }
            complete(true);
          };
          const timeout = setTimeout(() => complete(false), 8000);
          observer = new MutationObserver(fill);
          observer.observe(document.documentElement, { childList: true, subtree: true });
          fill();
        });
        """#, arguments: ["query": query], in: nil, in: .defaultClient) { [weak self] result in
            if case .success(let value) = result, value as? Bool == true { return }
            self?.commandMessage = "Search for ‘\(query)’ using this source’s search control."
        }
    }

    func goBack() {
        pendingResume = nil
        storedWebView?.goBack()
    }

    func goForward() {
        pendingResume = nil
        storedWebView?.goForward()
    }

    var isAwaitingResume: Bool { pendingResume != nil }

    func resume(_ item: PlaybackItem) {
        let current = PlaybackHistory.normalizedURL(currentURL, service: service)
        if current != item.url || storedWebView == nil { load(item.url) }
        pendingResume = (PlaybackHistory.normalizedURL(item.url, service: service), item.position, item.duration, Date().addingTimeInterval(90), true)
        if video.hasVideo, abs(video.duration - item.duration) < max(5, item.duration * 0.02), current == item.url {
            pendingResume = nil
            command("position", value: item.position)
            command("play")
        }
    }

    func setSuspended(_ suspended: Bool) {
        guard suspended != isSuspended else { return }
        isSuspended = suspended
        if suspended { bufferingTask?.cancel(); bufferingTask = nil }
        else if video.waiting { updatePlaybackHealth(video) }
        lastUsed = Date()
        storedWebView?.setAllMediaPlaybackSuspended(suspended)
        applyVideoSettings()
    }

    /// Opt-in idle unloading preserves cookies and the last page, but discards the site's in-memory state.
    func unloadIfIdle(before date: Date) {
        guard isSuspended, lastUsed < date, !video.pictureInPicture, storedWebView != nil else { return }
        restoreURL = currentURL
        storedWebView?.stopLoading()
        storedWebView?.configuration.userContentController.removeScriptMessageHandler(forName: VideoScript.messageName, contentWorld: .defaultClient)
        storedWebView?.configuration.userContentController.removeScriptMessageHandler(forName: VideoScript.fullscreenRouteName, contentWorld: .page)
        observations.removeAll()
        frames.removeAll(); activeFrame = nil; activeFrameID = nil
        storedWebView = nil
        video = VideoState()
        isLoading = false
        hasPainted = false
    }

    func command(_ action: String, value: Double = 0) {
        guard let storedWebView else { return }
        commandMessage = nil
        storedWebView.callAsyncJavaScript(
            "if (!window.__streamyVideo) return 'No accessible video was found. Use the service’s player controls.'; return await window.__streamyVideo.command(action, value);",
            arguments: ["action": action, "value": value], in: activeFrame, in: .defaultClient
        ) { [weak self] result in
            switch result {
            case .success(let response): self?.commandMessage = response as? String
            case .failure: self?.commandMessage = "The player did not respond. Use the service’s controls."
            }
        }
    }

    func showMessage(_ message: String) { commandMessage = message }

    func dismissMessage() { commandMessage = nil }

    func pauseMedia() {
        storedWebView?.pauseAllMediaPlayback()
    }

    func reload() { retryPlayback() }

    func restoreSession(_ session: SourceSession) {
        guard storedWebView == nil, SessionStore.canSave(session.url, service: service) else { return }
        restoreURL = session.url
        restoredSession = session
        recoverySession = session
    }

    private func prepareRestore(_ session: SourceSession, play: Bool) {
        if session.isLive { pendingLivePause = !play; return }
        if let position = session.position, let duration = session.duration, position > 0, duration > 30, position < duration - 5 {
            pendingResume = (PlaybackHistory.normalizedURL(session.url, service: service), position, duration, Date().addingTimeInterval(90), play)
        }
    }

    var recoveryURL: URL { retryURL ?? currentURL }

    func retryPlayback() {
        let target = retryURL ?? currentURL
        let snapshot = recoverySession
        setSuspended(false)
        load(target)
        if let snapshot, PlaybackHistory.normalizedURL(snapshot.url, service: service) == PlaybackHistory.normalizedURL(target, service: service) {
            prepareRestore(snapshot, play: snapshot.wasPlaying)
        }
        retryURL = nil
        isRecovering = true
    }

    func dismissPlaybackIssue() { playbackIssue = nil }

    private func navigationFailed(_ error: Error) {
        let error = error as NSError
        guard error.code != NSURLErrorCancelled else { return }
        bufferingTask?.cancel(); bufferingTask = nil; isLoading = false; isRecovering = false
        let candidate = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        retryURL = candidate.flatMap { service.owns(host: $0.host ?? "") ? $0 : nil } ?? currentURL
        switch error.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut:
            playbackIssue = "The connection was interrupted. Reconnect, then retry this title."
        default: playbackIssue = "This page could not load. Retry, or open it in Safari."
        }
    }

    private func updatePlaybackHealth(_ state: VideoState) {
        if let code = state.errorCode, code > 1 {
            bufferingTask?.cancel(); bufferingTask = nil; isRecovering = false; retryURL = currentURL
            switch code {
            case 2: playbackIssue = "The video connection failed. Reconnect, then retry playback."
            case 3: playbackIssue = "The player could not decode this video. Retry, or try Safari."
            default: playbackIssue = "This player could not load the video format. Try its controls or open the title in Safari."
            }
        } else if state.playing && !state.waiting {
            bufferingTask?.cancel(); bufferingTask = nil; playbackIssue = nil; isRecovering = false
        } else if state.waiting && !isSuspended && bufferingTask == nil {
            bufferingTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, self.video.waiting, !self.isSuspended else { return }
                self.playbackIssue = "Playback is taking longer to buffer. You can keep waiting or retry."
                self.retryURL = self.currentURL
            }
        } else if !state.waiting {
            bufferingTask?.cancel(); bufferingTask = nil
        }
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
        configuration.userContentController.addUserScript(VideoScript.fullscreenRouteScript())
        configuration.userContentController.addScriptMessageHandler(FullscreenRouteProxy(target: self), contentWorld: .page, name: VideoScript.fullscreenRouteName)
        let webView = WKWebView(frame: .zero, configuration: configuration)

        if service == .sonyliv,
           let url = Bundle.main.url(forResource: "google-ima3", withExtension: "js", subdirectory: "SonyLIV"),
           let script = try? String(contentsOf: url, encoding: .utf8) {
            let rules = #"[{"trigger":{"url-filter":"^https://imasdk\\.googleapis\\.com/js/sdkloader/ima3\\.js([?].*)?$","resource-type":["script"]},"action":{"type":"block"}}]"#
            sonySetup = Task { @MainActor in
                do {
                    guard let list = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "streamy-sonyliv-ima3-v1", encodedContentRuleList: rules) else { return false }
                    webView.configuration.userContentController.add(list)
                    let guarded = "if (location.hostname === 'sonyliv.com' || location.hostname.endsWith('.sonyliv.com')) {\n" + script + "\n}"
                    webView.configuration.userContentController.addUserScript(WKUserScript(source: guarded, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
                    return true
                } catch { return false }
            }
        }

        webView.setAllMediaPlaybackSuspended(isSuspended)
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
            webView.observe(\.fullscreenState, options: [.new]) { [weak self] _, _ in self?.scheduleSync() },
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

    @ObservationIgnored private var displayWindow: EdgeToEdgeVideoWindow?
    @ObservationIgnored private weak var displayReturnHost: NSView?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    /// True while Streamy's own edge-to-edge video window shows this service.
    private(set) var fillsDisplay = false

    /// Native and WebKit full screen place content below the camera housing (`NSScreen.safeAreaInsets`).
    /// On such a display, Streamy instead moves this web view into a borderless window spanning
    /// `NSScreen.frame` and isolates the video. Returns false when native WebKit full screen should be used.
    func toggleDisplayFullscreen() -> Bool {
        if fillsDisplay { exitDisplayFullscreen(); return true }
        guard VideoPreferences.usesEntireDisplay, let webView = storedWebView,
              webView.fullscreenState == .notInFullscreen, !video.pictureInPicture,
              let host = webView.superview, let screen = webView.window?.screen,
              screen.safeAreaInsets.top > 0 else { return false }
        let window = EdgeToEdgeVideoWindow(screen: screen)
        window.title = service.displayName
        window.onExit = { [weak self] in self?.exitDisplayFullscreen() }
        window.onKey = { [weak self] in self?.onPresentationChange?() }
        rememberPageFocus(webView)
        displayWindow = window
        displayReturnHost = host
        fillsDisplay = true
        video.inFullscreen = true
        webView.frame = window.contentView?.bounds ?? .zero
        webView.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(webView)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(webView)
        restorePageFocus(webView)
        // Follow resolution changes on the original display; exit if that display is gone.
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let window = self.displayWindow else { return }
                if !window.refitToOriginalDisplay() { self.exitDisplayFullscreen() }
            }
        }
        applyVideoSettings()
        onPresentationChange?()
        return true
    }

    /// Moving the web view between windows lets WebKit give focus to the page's first text field (YouTube's search),
    /// so Space and the player's letter shortcuts would type there. Keep whatever had focus before the move.
    private func rememberPageFocus(_ webView: WKWebView) {
        webView.callAsyncJavaScript("window.__streamyFocus = document.activeElement;", in: nil, in: .defaultClient, completionHandler: nil)
    }

    private func restorePageFocus(_ webView: WKWebView) {
        Task { @MainActor [weak webView] in
            // WebKit can move focus once the window settles as key, so check twice.
            for (delay, last) in [(250, false), (550, true)] {
                try? await Task.sleep(for: .milliseconds(delay))
                webView?.callAsyncJavaScript(#"""
                const before = window.__streamyFocus;
                if (last) window.__streamyFocus = null;
                const now = document.activeElement;
                if (!now || now === before || !now.matches?.('input, textarea, [contenteditable]:not([contenteditable="false"])')) return;
                now.blur();
                if (before?.isConnected && before !== document.body) before.focus({ preventScroll: true });
                """#, arguments: ["last": last], in: nil, in: .defaultClient, completionHandler: nil)
            }
        }
    }

    /// A page's own full-screen request (provider button, double-click, F key). True when Streamy handled it;
    /// false lets the page continue with WebKit full screen.
    func routePageFullscreen() -> Bool {
        if fillsDisplay { exitDisplayFullscreen(); return true }
        return video.hasVideo && toggleDisplayFullscreen()
    }

    func exitDisplayFullscreen() {
        guard let window = displayWindow else { return }
        displayWindow = nil
        fillsDisplay = false
        video.inFullscreen = fullscreenState != .notInFullscreen
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        applyVideoSettings()
        // Return the web view only if no other host took it while it was away.
        if let webView = storedWebView, webView.window === window {
            rememberPageFocus(webView)
            defer { restorePageFocus(webView) }
            if let host = displayReturnHost, (host as? WebViewContainer.HostView)?.retired != true, let hostWindow = host.window {
                webView.frame = host.bounds
                webView.autoresizingMask = [.width, .height]
                host.addSubview(webView)
                hostWindow.makeKeyAndOrderFront(nil)
                hostWindow.makeFirstResponder(webView)
            } else {
                // SwiftUI replaced the original host while the video was full screen: hand it to the current one.
                webView.removeFromSuperview()
                NotificationCenter.default.post(name: WebViewContainer.webViewReturned, object: webView)
                if let hostWindow = webView.window {
                    hostWindow.makeKeyAndOrderFront(nil)
                    hostWindow.makeFirstResponder(webView)
                }
            }
        }
        displayReturnHost = nil
        window.dismiss()
        onPresentationChange?()
    }

    private func syncState(from webView: WKWebView) {
        let oldFullscreen = fullscreenState
        fullscreenState = webView.fullscreenState
        if oldFullscreen != fullscreenState { onPresentationChange?() }
        let previousURL = url
        let previousTitle = title
        if let pageTitle = webView.title, !pageTitle.isEmpty {
            title = pageTitle
        } else {
            title = service.displayName
        }
        url = webView.url
        isLoading = webView.isLoading
        estimatedProgress = webView.estimatedProgress
        if !hasPainted, (webView.title?.isEmpty == false) || !webView.isLoading || webView.estimatedProgress >= 0.6 { hasPainted = true }
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if let url = webView.url, previousURL != url || previousTitle != title { onPageChange(service, title, url) }
    }
}
