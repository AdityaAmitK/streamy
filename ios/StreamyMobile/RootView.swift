import SwiftUI

enum AppTab: Hashable { case home, watchlist, history, settings, search }

/// A full shelf opened as a grid ("See All").
struct ShelfRoute: Hashable {
    let name: String
    let titles: [CatalogTitle]
}

/// A bottom tab bar on iPhone and iPad alike.
struct RootView: View {
    let workspace: MobileWorkspace
    @State private var tab: AppTab = .home
    @Environment(\.horizontalSizeClass) private var sizeClass

    init(workspace: MobileWorkspace) {
        self.workspace = workspace
        ArtworkCacheSetup.once
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Home", systemImage: "house", value: .home) {
                HomeScreen(workspace: workspace, tab: $tab).sizeClass(sizeClass)
            }
            Tab("Watchlist", systemImage: "bookmark", value: .watchlist) {
                WatchlistScreen(workspace: workspace, tab: $tab).sizeClass(sizeClass)
            }
            .badge(workspace.favorites.unwatchedCount)
            Tab("History", systemImage: "clock.arrow.circlepath", value: .history) {
                HistoryScreen(workspace: workspace).sizeClass(sizeClass)
            }
            Tab("Settings", systemImage: "gearshape", value: .settings) {
                SettingsScreen(workspace: workspace).sizeClass(sizeClass)
            }
            Tab(value: .search, role: .search) {
                SearchScreen(workspace: workspace, tab: $tab).sizeClass(sizeClass)
            }
        }
        .tabViewStyle(.tabBarOnly)
        .fullScreenCover(item: Bindable(InAppPlayer.shared).session) { InAppPlayerScreen(session: $0) }
        .sheet(isPresented: Bindable(WatchPartyStore.shared).isPresented) {
            WatchPartyView(store: WatchPartyStore.shared)
        }
        .onOpenURL { url in
            _ = WatchPartyStore.shared.handleDeepLink(url)
        }
        .onAppear {
            WatchPartyStore.shared.onOpenMedia = { url, _ in
                let openNow = {
                    if !InAppPlayer.shared.openForWatchParty(url) {
                        NativePlayback.open(url)
                    }
                }
                if WatchPartyStore.shared.isPresented {
                    WatchPartyStore.shared.isPresented = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        openNow()
                    }
                } else {
                    openNow()
                }
            }
        }
        // A compact size class puts the tab bar at the bottom on iPad too, with no sidebar; each screen gets the real
        // size class back so iPad layouts stay roomy.
        .environment(\.horizontalSizeClass, .compact)
        .onReceive(NotificationCenter.default.publisher(for: LocalCredentials.changed)) { _ in
            // Keys entered in Settings turn on discovery without a relaunch.
            workspace.catalog.refreshCredentials()
        }
    }
}

private extension View {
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
