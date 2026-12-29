import AppKit
import Combine
import Observation
import SwiftUI

/// Persistent library data and paid-request accounting are shared; browsing state is per window.
@MainActor @Observable
final class StreamyWorkspace {
    let favorites = FavoritesStore()
    let recents = RecentsStore()
    let history = PlaybackHistory()
    let subscriptions = YouTubeSubscriptions()
    let sessions = SessionStore()
    let destinations = StreamingDestinationsStore()
    let followed = FollowedSeriesStore()
    let devices = DeviceDirectory.shared
    let settingsSync = SyncedSettings()
    var activeStore: WebViewStore?
    let initialWindowID = UUID()
    @ObservationIgnored private var requestedScreens: [UUID: NSScreen] = [:]
    @ObservationIgnored private var windowSessions: [UUID: StreamyWindowSession] = [:]
    @ObservationIgnored private var pendingPlayURL: URL?

    init() {
        AccountSync.shared.configure(sources: [favorites, history, followed, settingsSync])
        StreamyAccount.shared.beforeSignOut = {
            await RemotePlaybackController.shared.clearHostState()
            await AccountSync.shared.prepareForSignOut()
        }
        PlayRequests.open = { [weak self] url in self?.openReceived(url) }
        PlayRequests.startListening()
        RemotePlaybackController.shared.onCommand = { [weak self] action, value in
            self?.handleRemoteCommand(action, value: value)
        }
        RemotePlaybackController.shared.startHostListening()
    }

    /// A title sent from another device: opens in the active window's player when Streamy handles that service,
    /// otherwise in the default browser. Defers until a window is attached if the app just launched.
    private func openReceived(_ url: URL) {
        NSApp.activate()
        if let store = activeStore ?? windowSessions.values.first?.store {
            if store.mainWindow == nil {
                pendingPlayURL = url
                return
            }
            if let service = LinkHandoff.service(for: url, in: store.services) {
                store.mainWindow?.makeKeyAndOrderFront(nil)
                store.open(url, in: service)
            } else {
                NSWorkspace.shared.open(url)
            }
        } else {
            pendingPlayURL = url
        }
    }

    /// A playback command sent from another signed-in device (e.g. iPhone/iPad remote control).
    private func handleRemoteCommand(_ action: String, value: Double) {
        guard let store = activeStore ?? windowSessions.values.first?.store else { return }
        store.handleRemoteCommand(action, value: value)
    }

    func newWindowID() -> UUID {
        let id = UUID()
        if let screen = activeStore?.newWindowScreen ?? NSScreen.main { requestedScreens[id] = screen }
        return id
    }

    func attach(_ window: NSWindow, to store: WebViewStore, id: UUID) {
        guard store.mainWindow !== window else { return }
        store.attachMainWindow(window)
        window.tabbingMode = .disallowed
        window.collectionBehavior.remove([.fullScreenAuxiliary, .fullScreenNone, .fullScreenAllowsTiling])
        window.collectionBehavior.insert([StreamyBuild.isPersonal ? .fullScreenNone : .fullScreenPrimary, .fullScreenDisallowsTiling])
        let requested = requestedScreens.removeValue(forKey: id)
        // Apply after SwiftUI's initial placement, touching only this newly created window.
        Task { @MainActor [weak window, weak store] in
            guard let window, let store, self.windowSessions[id]?.store === store,
                  !store.fullscreenTransitioning, !window.styleMask.contains(.fullScreen) else { return }
            let screen = requested.flatMap { NSScreen.screens.contains($0) ? $0 : nil }
            if let screen {
                let area = screen.visibleFrame
                let size = NSSize(width: min(window.frame.width, area.width), height: min(window.frame.height, area.height))
                window.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height), display: true)
            }
            if StreamyBuild.isPersonal { store.enterAppWindowFullscreen(on: screen ?? window.screen ?? NSScreen.main) }
        }
        if let pending = pendingPlayURL {
            pendingPlayURL = nil
            Task { @MainActor [weak self] in self?.openReceived(pending) }
        }
    }

    func updateAppPresentation() {
        guard StreamyBuild.isPersonal else { return }
        let fullscreen = windowSessions.values.contains { session in
            session.store.appWindowFullscreen && session.store.mainWindow?.isMainWindow == true
        }
        WebViewStore.setAppPresentation(fullscreen: fullscreen)
    }

    func session(for id: UUID) -> StreamyWindowSession {
        if let existing = windowSessions[id] { return existing }
        let session = StreamyWindowSession(store: makeStore(), catalog: makeCatalog())
        windowSessions[id] = session
        return session
    }
    @ObservationIgnored lazy var settingsStore = makeStore()
    @ObservationIgnored lazy var settingsCatalog = makeCatalog()

    func makeStore() -> WebViewStore {
        let store = WebViewStore(recents: recents, history: history, sessions: sessions, subscriptions: subscriptions)
        store.onActivate = { [weak self, weak store] in if let store { self?.activate(store) } }
        return store
    }
    /// Follows the signed-in account; every window calls this, only an actual account change does anything.
    func followAccount(_ id: String?) async {
        await AccountSync.shared.follow(account: id)
    }
    func makeCatalog() -> CatalogStore { CatalogStore(destinations: destinations, followed: followed) }
    func activate(_ store: WebViewStore) {
        store.resumeVisibleSource()
        guard activeStore !== store else { return }
        activeStore?.deactivateMediaControls()
        activeStore = store
        store.activateMediaControls()
    }
    func close(_ store: WebViewStore) {
        store.closeWindowSession()
        if activeStore === store { activeStore = nil }
        if let id = windowSessions.first(where: { $0.value.store === store })?.key { windowSessions.removeValue(forKey: id) }
        updateAppPresentation()
        if windowSessions.isEmpty {
            Task { await RemotePlaybackController.shared.clearHostState() }
        }
    }
}

@MainActor
struct StreamyWindowSession {
    let store: WebViewStore
    let catalog: CatalogStore
}

struct StreamyWindow: View {
    let workspace: StreamyWorkspace
    let restoresSession: Bool
    private let id: UUID
    private let session: StreamyWindowSession
    private var store: WebViewStore { session.store }
    private var catalog: CatalogStore { session.catalog }

    init(workspace: StreamyWorkspace, id: UUID, restoresSession: Bool) {
        self.workspace = workspace
        self.id = id
        self.restoresSession = restoresSession
        self.session = workspace.session(for: id)
    }

    var body: some View {
        AccountGate {
            ContentView(store: store, favorites: workspace.favorites, catalog: catalog, restoresSession: restoresSession)
        }
            .safeAreaPadding(.top, store.appWindowTopInset)
            .background {
                if store.appWindowFullscreen { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
            }
            // Signing out (from Settings) swaps the library for sign-in; stop whatever was playing behind it.
            .onChange(of: StreamyAccount.shared.user == nil) { _, signedOut in if signedOut { store.showHome() } }
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .onOpenURL { url in
                if WatchPartyStore.shared.handleDeepLink(url) { return }
                if url.scheme == "streamy", url.host == "list",
                   let code = url.pathComponents.dropFirst().first, code.count == 6 {
                    store.showWatchlist()
                    Task { _ = await SharedWatchlistStore.shared.joinByCode(code) }
                    return
                }
                if url.host == "streamy.adityakinjawadekar.com",
                   url.pathComponents.count >= 3, url.pathComponents[1] == "list",
                   url.pathComponents[2].count == 6 {
                    store.showWatchlist()
                    Task { _ = await SharedWatchlistStore.shared.joinByCode(url.pathComponents[2]) }
                    return
                }
                guard let service = LinkHandoff.service(for: url, in: store.services) else { return }
                store.open(url, in: service)
            }
            .background(WindowLifecycle(onAttach: { workspace.attach($0, to: store, id: id) }, onActivate: { workspace.activate(store) }, onClose: { workspace.close(store) }, onFullscreenTransition: { store.setFullscreenTransitioning($0) }))
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
                if let window = notification.object as? NSWindow, store.ownsPresentation(window) { workspace.activate(store) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { notification in
                workspace.updateAppPresentation()
                if (notification.object as? NSWindow) === store.mainWindow { store.refitAppWindowFullscreen() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
                store.refitAppWindowFullscreen()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in store.flushHistory() }
            .onReceive(NotificationCenter.default.publisher(for: CatalogStore.credentialsChanged)) { _ in catalog.refreshCredentials() }
            // Any preference write posts this (often off the main thread); only source changes matter here.
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main)) { _ in
                guard store.sourcesChanged() else { return }
                LinkHandoff.publish(store.services)
            }
            .onAppear { LinkHandoff.publish(store.services) }
            .task(id: StreamyAccount.shared.user?.id) { await workspace.followAccount(StreamyAccount.shared.user?.id) }
    }
}

/// Scope menu/media-key routing and cleanup to the actual window, including title-bar close.
private struct WindowLifecycle: NSViewRepresentable {
    let onAttach: (NSWindow) -> Void
    let onActivate: () -> Void
    let onClose: () -> Void
    let onFullscreenTransition: (Bool) -> Void
    func makeNSView(context: Context) -> ObserverView { ObserverView(onAttach: onAttach, onActivate: onActivate, onClose: onClose, onFullscreenTransition: onFullscreenTransition) }
    func updateNSView(_ view: ObserverView, context: Context) { }
    static func dismantleNSView(_ view: ObserverView, coordinator: ()) { view.stopObserving() }

    final class ObserverView: NSView {
        let onAttach: (NSWindow) -> Void
        let onActivate: () -> Void
        let onClose: () -> Void
        let onFullscreenTransition: (Bool) -> Void
        private var tokens: [NSObjectProtocol] = []
        init(onAttach: @escaping (NSWindow) -> Void, onActivate: @escaping () -> Void, onClose: @escaping () -> Void, onFullscreenTransition: @escaping (Bool) -> Void) {
            self.onAttach = onAttach; self.onActivate = onActivate; self.onClose = onClose; self.onFullscreenTransition = onFullscreenTransition
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else { return }
            onAttach(window)
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.onFullscreenTransition(true) }
                })
            }
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.onFullscreenTransition(false) }
                })
            }
            tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onActivate() }
            })
            tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onClose() }
            })
            if window.isKeyWindow { Task { @MainActor [weak self] in self?.onActivate() } }
        }
        func stopObserving() {
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens.removeAll()
        }
    }
}
