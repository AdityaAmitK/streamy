import SwiftUI

enum AppTab: Hashable { case home, watchlist, party, settings, search }

/// A full shelf opened as a grid ("See All").
struct ShelfRoute: Hashable {
    let name: String
    let titles: [CatalogTitle]
}

/// A bottom tab bar on iPhone and iPad alike.
struct RootView: View {
    let workspace: MobileWorkspace
    @State private var tab: AppTab = .home
    @State private var showingRemote = false
    @Environment(\.horizontalSizeClass) private var sizeClass

    init(workspace: MobileWorkspace) {
        self.workspace = workspace
        ArtworkCacheSetup.once
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Home", systemImage: "house", value: .home) {
                HomeScreen(workspace: workspace, tab: $tab, openRemote: openRemote)
                    .remoteBar(openRemote)
                    .sizeClass(sizeClass)
            }
            Tab("Watchlist", systemImage: "bookmark", value: .watchlist) {
                WatchlistScreen(workspace: workspace, tab: $tab)
                    .remoteBar(openRemote)
                    .sizeClass(sizeClass)
            }
            .badge(workspace.favorites.unwatchedCount)
            Tab("Party", systemImage: "person.2.wave.2", value: .party) {
                WatchPartyScreen(workspace: workspace).sizeClass(sizeClass)
            }
            .badge(WatchPartyStore.shared.isInParty ? Text("LIVE") : nil)
            Tab("Settings", systemImage: "gearshape", value: .settings) {
                SettingsScreen(workspace: workspace)
                    .remoteBar(openRemote)
                    .sizeClass(sizeClass)
            }
            Tab(value: .search, role: .search) {
                SearchScreen(workspace: workspace, tab: $tab)
                    .remoteBar(openRemote)
                    .sizeClass(sizeClass)
            }
        }
        .tabViewStyle(.tabBarOnly)
        // A compact size class puts the tab bar at the bottom on iPad too, with no sidebar; each screen gets the real
        // size class back so iPad layouts stay roomy.
        .environment(\.horizontalSizeClass, .compact)
        .sheet(isPresented: $showingRemote) { RemoteControlSheet() }
        .onReceive(NotificationCenter.default.publisher(for: LocalCredentials.changed)) { _ in
            // Keys entered in Settings turn on discovery without a relaunch.
            workspace.catalog.refreshCredentials()
        }
        .onOpenURL { url in
            if url.scheme == "streamy", url.host == "list",
               let code = url.pathComponents.dropFirst().first, code.count == 6 {
                tab = .watchlist
                Task { _ = await SharedWatchlistStore.shared.joinByCode(code) }
            } else if WatchPartyStore.shared.handleDeepLink(url) {
                tab = .party
                if let code = WatchPartyStore.shared.pendingJoinCode {
                    WatchPartyStore.shared.pendingJoinCode = nil
                    Task { await WatchPartyStore.shared.joinParty(code: code) }
                }
            }
        }
    }
    private func openRemote() { showingRemote = true }
}

private extension View {
    func remoteBar(_ openRemote: @escaping () -> Void) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            RemotePlaybackMiniBar(openRemote: openRemote)
        }
    }

    func sizeClass(_ value: UserInterfaceSizeClass?) -> some View { environment(\.horizontalSizeClass, value) }
}

/// AsyncImage loads through the shared URL cache; give it room for a library's worth of artwork.
@MainActor enum ArtworkCacheSetup {
    static let once: Void = {
        URLCache.shared = URLCache(memoryCapacity: 60_000_000, diskCapacity: 300_000_000)
    }()
}

extension View {
    /// The pushed screens every library tab can reach.
    func libraryDestinations(_ workspace: MobileWorkspace) -> some View {
        navigationDestination(for: CatalogTitle.self) { TitleDetailScreen(title: $0, workspace: workspace) }
            .navigationDestination(for: ShelfRoute.self) { ShelfGridScreen(shelf: $0, workspace: workspace) }
    }
}

/// Every title in a shelf as a grid, so a long row can be scanned at once.
struct ShelfGridScreen: View {
    let shelf: ShelfRoute
    let workspace: MobileWorkspace
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visible = ServiceSelection.defaultVisible
    @State private var notice: CatalogNotice?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 160), spacing: 14, alignment: .top)], alignment: .leading, spacing: 20) {
                ForEach(shelf.titles, id: \.key) { title in
                    NavigationLink(value: title) { CatalogPoster(title: title, width: nil, showsKind: true) }
                        .buttonStyle(PressableButtonStyle())
                        .contextMenu {
                            CatalogTitleMenu(title: title, catalog: workspace.catalog, favorites: workspace.favorites, country: country,
                                             services: ServiceSelection.services(order: serviceOrder, visible: visible)) { notice = $0 }
                        }
                }
            }
            .padding(.vertical, 16)
            .pageColumn()
        }
        .libraryCanvas()
        .navigationTitle(shelf.name)
        .navigationBarTitleDisplayMode(.inline)
        .catalogNotice($notice)
    }
}
