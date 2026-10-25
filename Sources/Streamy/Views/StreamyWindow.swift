import AppKit
import Observation
import SwiftUI

/// Persistent library data and paid-request accounting are shared; browsing state is per window.
@MainActor @Observable
final class StreamyWorkspace {
    let favorites = FavoritesStore()
    let recents = RecentsStore()
    let history = PlaybackHistory()
    let sessions = SessionStore()
    let destinations = StreamingDestinationsStore()
    let followed = FollowedSeriesStore()
    var activeStore: WebViewStore?
    let initialWindowID = UUID()
    @ObservationIgnored private var windowSessions: [UUID: StreamyWindowSession] = [:]

    func session(for id: UUID) -> StreamyWindowSession {
        if let existing = windowSessions[id] { return existing }
        let session = StreamyWindowSession(store: makeStore(), catalog: makeCatalog())
        windowSessions[id] = session
        return session
    }
    @ObservationIgnored lazy var settingsStore = makeStore()
    @ObservationIgnored lazy var settingsCatalog = makeCatalog()

    func makeStore() -> WebViewStore {
        let store = WebViewStore(recents: recents, history: history, sessions: sessions)
        store.onActivate = { [weak self, weak store] in if let store { self?.activate(store) } }
        return store
    }
    func makeCatalog() -> CatalogStore { CatalogStore(destinations: destinations, followed: followed) }
    func activate(_ store: WebViewStore) {
        guard activeStore !== store else { return }
        activeStore?.deactivateMediaControls()
        activeStore = store
        store.activateMediaControls()
    }
    func close(_ store: WebViewStore) {
        store.closeWindowSession()
        if activeStore === store { activeStore = nil }
        if let id = windowSessions.first(where: { $0.value.store === store })?.key { windowSessions.removeValue(forKey: id) }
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
    private let session: StreamyWindowSession
    private var store: WebViewStore { session.store }
    private var catalog: CatalogStore { session.catalog }

    init(workspace: StreamyWorkspace, id: UUID, restoresSession: Bool) {
        self.workspace = workspace
        self.restoresSession = restoresSession
        self.session = workspace.session(for: id)
    }

    var body: some View {
        ContentView(store: store, favorites: workspace.favorites, catalog: catalog, restoresSession: restoresSession)
            .background(WindowLifecycle(onActivate: { workspace.activate(store) }, onClose: { workspace.close(store) }))
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in store.flushHistory() }
            .onReceive(NotificationCenter.default.publisher(for: CatalogStore.credentialsChanged)) { _ in catalog.refreshCredentials() }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in store.sourcesChanged() }
    }
}

/// Scope menu/media-key routing and cleanup to the actual window, including title-bar close.
private struct WindowLifecycle: NSViewRepresentable {
    let onActivate: () -> Void
    let onClose: () -> Void
    func makeNSView(context: Context) -> ObserverView { ObserverView(onActivate: onActivate, onClose: onClose) }
    func updateNSView(_ view: ObserverView, context: Context) { }
    static func dismantleNSView(_ view: ObserverView, coordinator: ()) { view.stopObserving() }

    final class ObserverView: NSView {
        let onActivate: () -> Void
        let onClose: () -> Void
        private var tokens: [NSObjectProtocol] = []
        init(onActivate: @escaping () -> Void, onClose: @escaping () -> Void) {
            self.onActivate = onActivate; self.onClose = onClose
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else { return }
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
