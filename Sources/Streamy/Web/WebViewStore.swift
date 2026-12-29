import AppKit
import Observation
import WebKit
import MediaPlayer

/// Holds one persistent web view controller per streaming service and tracks which one is shown.
/// Views read state from here; they should not own web views or routing logic.
@MainActor
@Observable
final class WebViewStore {
    private(set) var selectedService: StreamingService = .netflix
    private(set) var showsWatchlist = false
    private(set) var showsHome = true
    private(set) var showsHistory = false
    let recents: RecentsStore
    let history: PlaybackHistory
    let subscriptions: YouTubeSubscriptions
    let sessions: SessionStore
    var onActivate: (() -> Void)?
    @ObservationIgnored var watchPartySourceID: String?
    @ObservationIgnored private var handlesMediaKeys = false
    var showsSources = false
    private(set) var sourcesRevision = 0
    var services: [StreamingService] { _ = sourcesRevision; return StreamingService.allCases }
    var showsSearch = false
    private(set) var companionService: StreamingService?
    private(set) var companionDetached = false
    @ObservationIgnored private var companionWindow: WatchalongWindowController?
    @ObservationIgnored private(set) weak var mainWindow: NSWindow?
    private var windowedAppFrame: (frame: NSRect, style: NSWindow.StyleMask, movable: Bool)?
    var appWindowFullscreen: Bool { windowedAppFrame != nil }
    private(set) var appWindowTopInset: CGFloat = 0
    private var windowFullscreenTransitioning = false
    var fullscreenTransitioning: Bool {
        windowFullscreenTransitioning || selectedController.fullscreenTransitioning ||
            (companionService.map { controller(for: $0).fullscreenTransitioning } ?? false)
    }
    @ObservationIgnored private var launchPreferencesApplied = false
    @ObservationIgnored private var mainFullscreenTransitioning = false
    @ObservationIgnored private var companionFullscreenTransitioning = false
    @ObservationIgnored private var fullscreenTransitionTimeout: Task<Void, Never>?
    var miniPlayer = false {
        didSet {
            guard miniPlayer != oldValue else { return }
            for (service, controller) in controllers { controller.isolatesVideo = miniPlayer && service == selectedService }
        }
    }
    var musicMode = false
    var showsDiagnostics = false
    var showsShortcuts = false
    @ObservationIgnored private var nowPlayingService: StreamingService?
    @ObservationIgnored private var maintenance: Task<Void, Never>?
    @ObservationIgnored private var remoteTargets: [(MPRemoteCommand, Any)] = []
    /// Sources whose last report was playing, so a source that *starts* playing can be told apart from one that continues.
    @ObservationIgnored private var playingSources: Set<StreamingService> = []
    @ObservationIgnored private var engineObserver: NSObjectProtocol?

    @ObservationIgnored private var controllers: [StreamingService: ServiceWebController] = [:]

    init(recents: RecentsStore = RecentsStore(), history: PlaybackHistory = PlaybackHistory(), sessions: SessionStore = SessionStore(),
         subscriptions: YouTubeSubscriptions = YouTubeSubscriptions()) {
        self.recents = recents; self.history = history; self.sessions = sessions; self.subscriptions = subscriptions
        maintenance = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                if UserDefaults.standard.bool(forKey: "unloadIdleServices") {
                    for service in StreamingService.allCases where service != self.selectedService && service != self.companionService {
                        self.controller(for: service).unloadIfIdle(before: Date().addingTimeInterval(-1800))
                    }
                }
                self.history.flush()
                self.sessions.flush()
            }
        }
        engineObserver = NotificationCenter.default.addObserver(forName: PlaybackEngine.changed, object: nil, queue: .main) { [weak self] note in
            guard let service = note.object as? StreamingService else { return }
            MainActor.assumeIsolated { self?.engineChanged(service) }
        }
    }

    func attachMainWindow(_ window: NSWindow) { mainWindow = window }
    func setFullscreenTransitioning(_ active: Bool, companion: Bool = false) {
        if companion { companionFullscreenTransitioning = active }
        else { mainFullscreenTransitioning = active }
        fullscreenTransitionTimeout?.cancel()
        windowFullscreenTransitioning = mainFullscreenTransitioning || companionFullscreenTransitioning
        if windowFullscreenTransitioning {
            // AppKit reports failed transitions only to the window delegate, owned by SwiftUI.
            // Bound the input lock so a failed/cancelled system animation cannot leave it stuck.
            fullscreenTransitionTimeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                self?.mainFullscreenTransitioning = false
                self?.companionFullscreenTransitioning = false
                self?.windowFullscreenTransitioning = false
            }
        }
    }
    var newWindowScreen: NSScreen? {
        controllers.values.first { $0.presentationWindow?.isKeyWindow == true }?.presentationWindow?.screen ??
            (companionHasFocus ? companionWindow?.window?.screen : mainWindow?.screen)
    }
    func ownsPresentation(_ window: NSWindow) -> Bool {
        mainWindow === window || companionWindow?.window === window || controllers.values.contains { $0.presentationWindow === window }
    }

    func toggleFullScreen() {
        guard !fullscreenTransitioning else { return }
        let target = navigationController
        if target.fillsDisplay { target.exitDisplayFullscreen(); return }
        guard target.video.hasVideo else { return }
        if target.fullscreenState == .notInFullscreen, target.toggleDisplayFullscreen() { return }
        target.command("fullscreen")
    }

    func setUsesEntireDisplay(_ enabled: Bool) {
        VideoPreferences.usesEntireDisplay = enabled
        // The player applies the same rule itself: turning it off ends a full-display presentation.
        PlayerHost.shared.setUsesEntireDisplay(enabled)
        if !enabled { for controller in controllers.values where !controller.usesPlayerHost { controller.exitDisplayFullscreen() } }
    }

    func toggleWindowFullScreen() {
        let companion = companionHasFocus
        guard !fullscreenTransitioning, let window = companion ? companionWindow?.window : mainWindow else { return }
        if !companion && miniPlayer { selectedController.showMessage("Exit Mini-player before entering full screen."); return }
        if !companion && StreamyBuild.isPersonal {
            if appWindowFullscreen { exitAppWindowFullscreen() }
            else { enterAppWindowFullscreen(on: window.screen ?? NSScreen.main) }
            return
        }
        setFullscreenTransitioning(true, companion: companion)
        window.toggleFullScreen(nil)
    }

    static func setAppPresentation(fullscreen: Bool) {
        let options: NSApplication.PresentationOptions = fullscreen ? [.autoHideDock, .autoHideMenuBar] : []
        if NSApp.presentationOptions != options { NSApp.presentationOptions = options }
    }

    func enterAppWindowFullscreen(on screen: NSScreen?) {
        guard let window = mainWindow, let screen, !appWindowFullscreen else { return }
        windowedAppFrame = (window.frame, window.styleMask, window.isMovable)
        // Keep the SwiftUI window and its responders while spanning the physical display.
        window.styleMask.insert(.fullSizeContentView)
        window.styleMask.remove(.resizable)
        window.isMovable = false
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        window.ignoresScreenConstraint = true
        if window.isMainWindow { Self.setAppPresentation(fullscreen: true) }
        fitAppWindow(window, to: screen)
    }

    private func exitAppWindowFullscreen() {
        guard let window = mainWindow, let original = windowedAppFrame else { return }
        windowedAppFrame = nil
        appWindowTopInset = 0
        window.ignoresScreenConstraint = false
        if window.isMainWindow { Self.setAppPresentation(fullscreen: false) }
        window.styleMask = original.style
        window.isMovable = original.movable
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = false
        }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        if let visible, !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(original.frame) }) {
            window.setFrame(visible.insetBy(dx: 40, dy: 40), display: true)
        } else {
            window.setFrame(original.frame, display: true)
        }
    }

    func refitAppWindowFullscreen() {
        guard appWindowFullscreen, let window = mainWindow, let screen = window.screen ?? NSScreen.main else { return }
        fitAppWindow(window, to: screen)
    }

    private func fitAppWindow(_ window: NSWindow, to screen: NSScreen) {
        if window.frame != screen.frame { window.setFrame(screen.frame, display: true) }
        // The window background fills the strip alongside the camera while controls stay below it.
        appWindowTopInset = max(0, screen.safeAreaInsets.top - (screen.frame.maxY - window.frame.maxY))
    }

    func activateMediaControls() {
        guard !handlesMediaKeys else { return }
        handlesMediaKeys = true
        configureRemoteCommands()
        if let state = activeVideo { updateNowPlaying(service: selectedService, state: state) }
        else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    }

    func deactivateMediaControls() {
        if handlesMediaKeys {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        }
        handlesMediaKeys = false
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets.removeAll()
    }

    func closeWindowSession() {
        fullscreenTransitionTimeout?.cancel()
        deactivateMediaControls()
        maintenance?.cancel(); maintenance = nil
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        endWatchalong()
        for controller in controllers.values {
            controller.exitDisplayFullscreen(); controller.pauseMedia(); controller.setSuspended(true)
            if controller.usesPlayerHost { PlayerHost.shared.release(controller) }
        }
        flushHistory()
    }

    var selectedController: ServiceWebController {
        controller(for: selectedService)
    }

    @ObservationIgnored private var prewarmed = false
    /// Loads the first few sources in the background, suspended, so switching to them is instant.
    func prewarm(_ candidates: [StreamingService]) {
        guard !prewarmed else { return }
        prewarmed = true
        // Only WebKit sources: a Chromium source never gets a hidden WKWebView, and the player is not launched speculatively.
        for service in candidates.filter({ !$0.prefersSafari && $0 != selectedService && PlaybackEngine.engine(for: $0) == .webkit }).prefix(4)
            where controllers[service] == nil {
            let controller = controller(for: service)
            _ = controller.webView
            controller.setSuspended(true)
        }
    }

    /// A controller only if the service was already opened; never creates a web view.
    func existingController(for service: StreamingService) -> ServiceWebController? { controllers[service] }

    func controller(for service: StreamingService) -> ServiceWebController {
        if let controller = controllers[service] { return controller }
        let controller = ServiceWebController(service: service, engine: PlaybackEngine.engine(for: service), route: { [weak self] decision, url in
            self?.handleRoute(decision, url: url)
        }, onPageChange: { [weak self] service, title, url in
            guard let self else { return }
            self.recents.record(service: service, title: title, url: url)
            self.sessions.recordPage(service: service, title: title, url: url)
            if service == self.selectedService {
                WatchPartyStore.shared.reportLocalPlaybackPage(url, sourceID: self.watchPartySourceID)
            }
        }, onVideoUpdate: { [weak self] service, state in
            self?.handleVideoUpdate(service, state)
        })
        if let saved = sessions.source(service) { controller.restoreSession(saved) }
        controller.onPresentationChange = { [weak self, weak controller] in
            if controller?.presentationWindow?.isKeyWindow == true { self?.onActivate?() }
        }
        controllers[service] = controller
        return controller
    }

    @ObservationIgnored private var sourcesSignature = WebViewStore.currentSourcesSignature()
    /// Re-reads sources after a defaults change. Returns false (and re-renders nothing) when sources did not change.
    @discardableResult func sourcesChanged() -> Bool {
        let signature = Self.currentSourcesSignature()
        guard signature != sourcesSignature else { return false }
        sourcesSignature = signature
        sourcesRevision += 1
        return true
    }

    private static func currentSourcesSignature() -> [String] {
        let defaults = UserDefaults.standard
        let services = StreamingService.allCases
        return [defaults.data(forKey: SourceDefinition.storageKey)?.base64EncodedString() ?? "",
                defaults.string(forKey: "visibleServices") ?? "", defaults.string(forKey: "serviceOrder") ?? ""] +
            services.map { defaults.string(forKey: $0.destinationKey) ?? "" }
    }

    func saveSource(_ source: SourceDefinition) throws {
        if companionService?.rawValue == source.id { endWatchalong() }
        var sources = SourceDefinition.load()
        if let index = sources.firstIndex(where: { $0.id == source.id }) { sources[index] = source }
        else { sources.append(source) }
        try SourceDefinition.save(sources)
        let previous = UserDefaults.standard.string(forKey: "visibleServices") ?? StreamingService.builtIns.map(\.rawValue).joined(separator: ",")
        var visible = previous.split(separator: ",").map(String.init)
        if !visible.contains(source.id) { visible.append(source.id) }
        UserDefaults.standard.set(visible.joined(separator: ","), forKey: "visibleServices")
        if let service = StreamingService(rawValue: source.id) {
            controllers[service]?.setSuspended(true)
            controllers.removeValue(forKey: service)
        }
        sourcesChanged()
    }

    /// The service's persistent web view, created on first access.
    func webView(for service: StreamingService) -> WKWebView {
        controller(for: service).webView
    }

    // MARK: Playback engine

    /// The selected source plays in the Streamy Player window rather than this window.
    var selectedUsesPlayerHost: Bool { !showsLibrary && selectedController.usesPlayerHost }

    func showPlayerWindow() {
        guard selectedController.usesPlayerHost else { return }
        selectedController.showPlayerWindow()
    }

    /// The user switched a source between WebKit and Streamy Player: retire its controller (and page)
    /// and, if it is on screen, reopen it with the new engine. Sign-ins are per engine and never copied.
    private func engineChanged(_ service: StreamingService) {
        guard let old = controllers[service], old.engine != PlaybackEngine.engine(for: service) else { return }
        if service == companionService { endWatchalong() }
        old.exitDisplayFullscreen()
        old.pauseMedia()
        old.setSuspended(true)
        if old.usesPlayerHost {
            PlayerHost.shared.release(old)
            PlayerHost.shared.hideWindow()
        }
        playingSources.remove(service)
        controllers.removeValue(forKey: service)
        if service == selectedService && !showsLibrary {
            miniPlayer = false; musicMode = false
            selectInternally(service)
        }
    }

    // MARK: Watchalong

    /// Watchalong shares this window with a second WebKit page; a Chromium source has no page here to share.
    func canWatchalong(_ service: StreamingService) -> Bool {
        service != selectedService && services.contains(service) && PlaybackEngine.engine(for: service) == .webkit
    }

    func startWatchalong(_ service: StreamingService) {
        guard canWatchalong(service) else { return }
        endWatchalong()
        miniPlayer = false
        enableSource(service)
        companionService = service
        controller(for: service).setSuspended(false)
    }

    func endWatchalong() {
        guard let service = companionService else { return }
        let window = companionWindow
        companionWindow = nil
        companionService = nil
        companionDetached = false
        setFullscreenTransitioning(false, companion: true)
        controller(for: service).exitDisplayFullscreen()
        controller(for: service).pauseMedia()
        controller(for: service).setSuspended(true)
        window?.onClose = nil
        window?.close()
        flushHistory()
    }

    var canMoveWatchalong: Bool {
        guard let companionService else { return false }
        return !fullscreenTransitioning && controller(for: companionService).fullscreenState == .notInFullscreen && !controller(for: companionService).fillsDisplay && companionWindow?.window?.styleMask.contains(.fullScreen) != true
    }

    func detachWatchalong(to screen: NSScreen? = nil) {
        guard canMoveWatchalong, let service = companionService else { return }
        companionDetached = true
        if companionWindow == nil {
            companionWindow = WatchalongWindowController(controller: controller(for: service), onClose: { [weak self] in self?.endWatchalong() }, onActivate: { [weak self] in self?.onActivate?() }, onFullscreenTransition: { [weak self] active in self?.setFullscreenTransitioning(active, companion: true) })
        }
        companionWindow?.show(on: screen)
    }

    func returnWatchalongToSplit() {
        guard canMoveWatchalong else { return }
        let window = companionWindow
        companionWindow = nil
        window?.onClose = nil
        window?.close()
        companionDetached = false
    }

    /// Apply launch navigation once; WebKit fullscreen can make SwiftUI views reappear.
    func beginWindowSession(restoresSession: Bool, startService: String, visibleServices: [StreamingService]) {
        guard !launchPreferencesApplied else { return }
        launchPreferencesApplied = true
        if !restoresSession || startService == "home" { showHome() }
        else if startService == "lastSession" { restoreLastSession() }
        else { restoreSelection(from: startService) }
        if !showsLibrary, !visibleServices.contains(selectedService), let first = visibleServices.first { select(first) }
    }

    // MARK: Selection

    func select(_ service: StreamingService) {
        if service.prefersSafari {
            openInSafari(controller(for: service).currentURL)
            return
        }
        selectInternally(service)
    }

    func enableSource(_ service: StreamingService) {
        let saved = UserDefaults.standard.string(forKey: "visibleServices") ?? services.map(\.rawValue).joined(separator: ",")
        if !saved.split(separator: ",").contains(Substring(service.rawValue)) {
            UserDefaults.standard.set(saved.isEmpty ? service.rawValue : saved + "," + service.rawValue, forKey: "visibleServices")
        }
    }

    private func selectInternally(_ service: StreamingService) {
        if service != selectedService { musicMode = false; miniPlayer = false }
        if service == companionService { endWatchalong() }
        enableSource(service)
        for other in StreamingService.allCases where other != service && other != companionService {
            let controller = controller(for: other)
            if !controller.video.pictureInPicture { controller.setSuspended(true) }
        }
        controller(for: service).setSuspended(false)
        selectedService = service
        // A Chromium source shows (and if needed launches) the player window, placed over this window when it opens.
        if controller(for: service).usesPlayerHost { controller(for: service).present(frame: mainWindow?.frame) }
        sessions.select(section: "source", source: service)
        showsWatchlist = false
        showsHome = false
        showsSearch = false
        showsHistory = false
        if nowPlayingService == nil || nowPlayingService == service || !controller(for: nowPlayingService ?? service).video.pictureInPicture {
            updateNowPlaying(service: service, state: controller(for: service).video)
        }
    }

    func showWatchlist() {
        sessions.select(section: "watchlist")
        pauseForLibrary()
        miniPlayer = false
        showsSearch = false
        showsWatchlist = true
        showsHome = false
        showsHistory = false
    }

    func showHistory() {
        sessions.select(section: "history")
        pauseForLibrary()
        miniPlayer = false
        showsSearch = false
        showsWatchlist = false
        showsHome = false
        showsHistory = true
    }

    func showHome() {
        sessions.select(section: "home")
        pauseForLibrary()
        miniPlayer = false
        showsSearch = false
        showsWatchlist = false
        showsHistory = false
        showsHome = true
    }

    func show(_ section: AppSection) {
        switch section {
        case .search: showSearch()
        case .home: showHome()
        case .service(let service): select(service)
        case .watchlist: showWatchlist()
        case .history: showHistory()
        }
    }

    /// Called once on launch. Explicit Home/source launch preferences still take precedence.
    @discardableResult func restoreLastSession() -> Bool {
        switch sessions.section {
        case "source":
            guard let service = sessions.selectedSource, services.contains(service) else { showHome(); return false }
            selectInternally(service)
        case "watchlist": showWatchlist()
        case "history": showHistory()
        case "search": showSearch()
        default: showHome()
        }
        return true
    }

    /// Restores the last-selected service from persisted storage.
    func restoreSelection(from rawValue: String) {
        guard let service = StreamingService(rawValue: rawValue) else { return }
        select(service)
    }

    /// Switches to `service` and loads `url` in its view.
    func open(_ url: URL, in service: StreamingService) {
        launchPreferencesApplied = true
        if service.prefersSafari { openInSafari(url); return }
        selectInternally(service)
        controller(for: service).load(url)
    }

    func source(for destination: StreamingDestination) -> StreamingService? {
        if let host = destination.url?.host, let source = services.first(where: { $0.owns(host: host) }) { return source }
        return services.first { $0.matchesCatalogProvider(destination.service.name) }
    }

    func openDestination(_ destination: StreamingDestination) {
        guard let url = destination.url else { return }
        if let source = source(for: destination) { open(url, in: source) }
        else { ExternalLinks.openInDefaultBrowser(url) }
    }

    func searchTitle(_ title: String, in service: StreamingService) {
        if service.prefersSafari { openInSafari(service.searchURL(for: title)); return }
        selectInternally(service)
        controller(for: service).searchTitle(title)
    }

    func resume(_ item: PlaybackItem) {
        if item.service.prefersSafari { openInSafari(item.url); return }
        selectInternally(item.service)
        controller(for: item.service).resume(item)
    }

    func showSearch() { sessions.select(section: "search"); pauseForLibrary(); showsSearch = true; showsHome = false; showsWatchlist = false; showsHistory = false; miniPlayer = false }

    func playbackCommand(_ action: String, value: Double = 0) {
        if action == "fullscreen" { toggleFullScreen(); return }
        if action == "play" || action == "toggle" || action == "live" { selectedController.setSuspended(false) }
        selectedController.command(action, value: value)
    }

    func syncWatchPartyPlayback(playing: Bool, position: Double, rate: Double, isLive: Bool) {
        if playing { selectedController.setSuspended(false) }
        selectedController.syncPlayback(playing: playing, position: position, rate: rate, isLive: isLive)
    }

    /// Library pages hide WebKit sources, so they are suspended; the player window stays on screen and keeps playing.
    private func pauseForLibrary() {
        musicMode = false
        if !selectedController.video.pictureInPicture { selectedController.setSuspended(true) }
        history.flush()
        sessions.flush()
    }

    func toggleMiniPlayer() {
        if selectedController.usesPlayerHost {
            selectedController.showMessage("\(selectedService.displayName) plays in the Streamy Player window. Use Picture in Picture for a small floating video.")
            return
        }
        if companionService != nil && !companionDetached {
            selectedController.showMessage("Move the watchalong to a separate window before using Mini-player.")
            return
        }
        guard activeVideo?.hasVideo == true else { return }
        if appWindowFullscreen || selectedController.fullscreenState != .notInFullscreen || selectedController.webView.window?.styleMask.contains(.fullScreen) == true || selectedController.video.inFullscreen {
            selectedController.showMessage("Exit full screen before entering Mini-player.")
            return
        }
        miniPlayer.toggle()
    }

    func flushHistory() { history.flush(); sessions.flush() }

    private var companionHasFocus: Bool {
        guard let service = companionService, let key = NSApp.keyWindow else { return false }
        return companionWindow?.window === key || controller(for: service).presentationWindow === key
    }

    var navigationController: ServiceWebController {
        if companionHasFocus, let companionService { return controller(for: companionService) }
        return selectedController
    }

    // MARK: Navigation commands for the focused source

    /// ⌘W: reset the current service to its home page and return to Home; on library pages, close the window.
    func closeCurrent() {
        if navigationController.fullscreenState != .notInFullscreen { navigationController.command("exitFullscreen"); return }
        if navigationController.fillsDisplay { navigationController.exitDisplayFullscreen(); return }
        if companionHasFocus { endWatchalong(); return }
        if showsLibrary {
            NSApp.keyWindow?.performClose(nil)
        } else if selectedController.usesPlayerHost {
            // The player keeps its page for next time; closing pauses it and puts its window away.
            selectedController.pauseMedia()
            PlayerHost.shared.hideWindow()
            showHome()
        } else {
            selectedController.pauseMedia()
            selectedController.load(selectedService.homeURL)
            sessions.recordPage(service: selectedService, title: selectedService.displayName, url: selectedService.homeURL)
            showHome()
        }
    }

    func goBack() {
        guard companionHasFocus || (!showsLibrary) else { return }
        navigationController.goBack()
    }

    func goForward() {
        guard companionHasFocus || (!showsLibrary) else { return }
        navigationController.goForward()
    }

    func reload() {
        guard companionHasFocus || (!showsLibrary) else { return }
        navigationController.reload()
    }

    func hardReload() {
        guard companionHasFocus || (!showsLibrary) else { return }
        navigationController.hardReload()
    }

    func openCurrentInSafari() {
        openInSafari(selectedController.playbackIssue == nil ? selectedController.currentURL : selectedController.recoveryURL)
    }

    private func openInSafari(_ url: URL) {
        // The source on screen only pauses: a suspended visible page cannot start its next video when the user returns.
        for service in StreamingService.allCases where service != companionService {
            let controller = controller(for: service)
            if (service == selectedService && !showsLibrary) || controller.usesPlayerHost { controller.pauseMedia() }
            else { controller.setSuspended(true) }
        }
        history.flush()
        ExternalLinks.openInSafari(url)
    }

    func copyCurrentLink() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(navigationController.currentURL.absoluteString, forType: .string)
        navigationController.showMessage("Link copied")
    }

    /// Saves the selected service's current page to the watchlist. Returns `false` if it was already saved.
    @discardableResult
    func addCurrentPageToWatchlist(_ favorites: FavoritesStore) -> Bool {
        guard companionHasFocus || (!showsLibrary) else { return false }
        let controller = navigationController
        let added = favorites.add(title: controller.title, service: controller.service, url: controller.currentURL, artwork: controller.video.artwork)
        controller.showMessage(added ? "Saved to Watchlist" : (favorites.lastError ?? "Already in your Watchlist"))
        return added
    }

    // MARK: Video

    /// The selected service's video, or nil on Home and Watchlist.
    var activeVideo: VideoState? {
        showsLibrary ? nil : selectedController.video
    }

    /// Like `activeVideo`, but only changes when a capability does; menus read this instead of per-second state.
    var activeAbilities: PlaybackAbilities? {
        showsLibrary ? nil : selectedController.abilities
    }

    var showsLibrary: Bool { showsHome || showsWatchlist || showsSearch || showsHistory }

    /// The source on screen must never stay suspended (for example after a trip to Safari), or its next video cannot play.
    func resumeVisibleSource() {
        guard !showsLibrary else { return }
        selectedController.setSuspended(false)
    }

    func setFillsVideo(_ enabled: Bool) {
        selectedController.setFillsVideo(enabled)
    }

    private func handleVideoUpdate(_ service: StreamingService, _ state: VideoState) {
        let controller = controller(for: service)
        if !controller.isAwaitingResume {
            sessions.recordVideo(service: service, state: state, url: state.pageURL ?? controller.currentURL, title: state.pageTitle.isEmpty ? controller.title : state.pageTitle)
            history.record(service: service, url: state.pageURL ?? controller.currentURL, title: state.pageTitle.isEmpty ? controller.title : state.pageTitle, state: state)
        }
        if service == selectedService {
            if state.hasVideo {
                WatchPartyStore.shared.reportLocalPlayback(
                    url: state.pageURL ?? controller.currentURL,
                    title: state.pageTitle.isEmpty ? controller.title : state.pageTitle,
                    playing: state.playing,
                    position: state.position,
                    duration: state.duration,
                    isAd: state.isAd,
                    buffering: state.waiting,
                    isLive: state.isLive,
                    intentSerial: state.intentSerial,
                    sourceID: watchPartySourceID
                )
            } else {
                WatchPartyStore.shared.reportLocalPlaybackEnded(sourceID: watchPartySourceID)
            }
        }
        let started = state.playing && playingSources.insert(service).inserted
        if !state.playing { playingSources.remove(service) }
        // The explicitly selected watchalong is allowed to play alongside the main source.
        // Media keys and Now Playing stay assigned to the main source.
        if service == companionService { return }
        if controller.usesPlayerHost {
            // The player window stays on screen whatever this window shows, so the most recent playback wins:
            // a title starting there pauses the others, and a title starting elsewhere pauses it (below).
            if started {
                for other in StreamingService.allCases where other != service && other != companionService {
                    let competitor = self.controller(for: other)
                    // The page on screen in this window is paused, not suspended, so it can start again when chosen.
                    if other == selectedService && !showsLibrary && !competitor.usesPlayerHost { competitor.pauseMedia() }
                    else { competitor.yieldPlayback() }
                }
            }
            if state.playing || nowPlayingService == service { updateNowPlaying(service: service, state: state) }
            return
        }
        if service != selectedService {
            if state.playing && selectedController.video.playing { controller.setSuspended(true); return }
            if started { pausePlayerSources() }
            if state.pictureInPicture && state.playing || nowPlayingService == service {
                updateNowPlaying(service: service, state: state)
            }
            return
        }
        if state.playing {
            for other in StreamingService.allCases where other != service && other != companionService {
                let competitor = self.controller(for: other)
                if !competitor.usesPlayerHost { competitor.setSuspended(true) }
            }
            if started { pausePlayerSources() }
        }
        updateNowPlaying(service: service, state: state)
    }

    /// A WebKit title started: pause what the player window is playing (Picture in Picture keeps going,
    /// as for WebKit). Only on the start of playback, so the player can win back by starting again.
    private func pausePlayerSources() {
        for source in PlaybackEngine.chromiumSources where source != companionService && PlaybackEngine.engine(for: source) == .chromium {
            PlayerHost.shared.pause(source, keepingPictureInPicture: true)
        }
    }

    private func updateNowPlaying(service: StreamingService, state: VideoState) {
        guard handlesMediaKeys else { return }
        let controller = controller(for: service)
        let currentURL = state.pageURL ?? controller.currentURL
        let normalizedURL = PlaybackHistory.normalizedURL(currentURL, service: service)
        let historyMatch = history.items.first {
            $0.service == service && PlaybackHistory.normalizedURL($0.url, service: $0.service) == normalizedURL
        }
        let resolvedTitle = PageTitle.clean(state.pageTitle, service: service)
            ?? PageTitle.clean(controller.title, service: service)
            ?? historyMatch?.displayTitle
            ?? PageTitle.fallback(for: currentURL, service: service)
        let resolvedArtwork = state.artwork ?? historyMatch?.artwork
        RemotePlaybackController.shared.publishHostState(
            service: service.rawValue,
            serviceName: service.displayName,
            title: resolvedTitle,
            url: currentURL,
            artwork: resolvedArtwork,
            hasVideo: state.hasVideo,
            playing: state.playing,
            position: state.position,
            duration: state.duration,
            isLive: state.isLive,
            volume: state.volume,
            muted: state.muted,
            playbackRate: state.playbackRate,
            inFullscreen: state.inFullscreen || controller.fullscreenState != .notInFullscreen,
            hasCaptions: state.hasCaptions,
            captionsEnabled: state.captionsEnabled
        )
        if controller.usesPlayerHost {
            // Streamy Player's Chromium publishes its own Now Playing entry and receives media keys for its
            // pages (MediaSession). Streamy steps aside so there is one owner; Streamy's own menus and
            // controls still reach the player through the control channel.
            nowPlayingService = state.hasVideo ? service : nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            return
        }
        if state.hasVideo {
            nowPlayingService = service
            var info: [String: Any] = [
                MPMediaItemPropertyTitle: state.pageTitle.isEmpty ? controller.title : state.pageTitle,
                MPMediaItemPropertyArtist: service.displayName,
                MPNowPlayingInfoPropertyIsLiveStream: state.isLive,
                MPNowPlayingInfoPropertyPlaybackRate: state.playing ? 1.0 : 0.0,
            ]
            if !state.isLive {
                info[MPMediaItemPropertyPlaybackDuration] = state.duration
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = state.position
            }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            MPNowPlayingInfoCenter.default().playbackState = state.playing ? .playing : .paused
        } else {
            nowPlayingService = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        }
    }

    func handleRemoteCommand(_ action: String, value: Double = 0) {
        if action == "fullscreen" {
            toggleFullScreen()
            return
        }
        remotePlaybackCommand(action, value: value)
    }

    private func remotePlaybackCommand(_ action: String, value: Double = 0) {
        let target = controller(for: nowPlayingService ?? selectedService)
        if action == "play" || action == "toggle" || action == "live" { target.setSuspended(false) }
        target.command(action, value: value)
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        for (command, action) in [(center.togglePlayPauseCommand, "toggle"), (center.playCommand, "play"), (center.pauseCommand, "pause")] {
            let target = command.addTarget { [weak self] _ in
                Task { @MainActor in self?.remotePlaybackCommand(action) }
                return .success
            }
            remoteTargets.append((command, target))
        }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        for (command, seconds) in [(center.skipForwardCommand, 10.0), (center.skipBackwardCommand, -10.0)] {
            let target = command.addTarget { [weak self] _ in
                Task { @MainActor in self?.remotePlaybackCommand("seek", value: seconds) }
                return .success
            }
            remoteTargets.append((command, target))
        }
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
