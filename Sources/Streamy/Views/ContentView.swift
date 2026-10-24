import SwiftUI

struct ContentView: View {
    let store: WebViewStore
    let favorites: FavoritesStore

    @AppStorage("lastSelectedService") private var lastSelectedService = StreamingService.netflix.rawValue

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .toolbar { toolbarContent }
        .onAppear {
            store.restoreSelection(from: lastSelectedService)
        }
        .onChange(of: store.selectedService) { _, newValue in
            lastSelectedService = newValue.rawValue
        }
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            Section("Services") {
                ForEach(StreamingService.allCases) { service in
                    Label(service.displayName, systemImage: service.symbolName)
                        .tag(AppSection.service(service))
                }
            }
            Section("Library") {
                Label("Watchlist", systemImage: "bookmark.fill")
                    .tag(AppSection.watchlist)
            }
        }
        .navigationSplitViewColumnWidth(min: 180, ideal: 200)
    }

    @ViewBuilder
    private var detail: some View {
        if store.showsWatchlist {
            WatchlistView(favorites: favorites) { item in
                store.open(item.url, in: item.service)
            }
        } else {
            let service = store.selectedService
            let controller = store.controller(for: service)
            WebViewContainer(webView: store.webView(for: service))
                .id(service)
                .overlay(alignment: .top) {
                    LoadingBar(controller: controller)
                }
                .navigationTitle(controller.title)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                store.goBack()
            } label: {
                Label("Back", systemImage: "chevron.backward")
            }
            .disabled(store.showsWatchlist || !store.selectedController.canGoBack)

            Button {
                store.goForward()
            } label: {
                Label("Forward", systemImage: "chevron.forward")
            }
            .disabled(store.showsWatchlist || !store.selectedController.canGoForward)

            Button {
                store.reload()
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .disabled(store.showsWatchlist)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                store.addCurrentPageToWatchlist(favorites)
            } label: {
                Label("Add to Watchlist", systemImage: "bookmark")
            }
            .disabled(store.showsWatchlist)

            Button {
                store.openCurrentInSafari()
            } label: {
                Label("Open in Safari", systemImage: "safari")
            }
            .disabled(store.showsWatchlist)
        }
    }

    /// Maps the store's selection to the sidebar list. Selecting a row updates the store.
    private var sidebarSelection: Binding<AppSection?> {
        Binding(
            get: { store.showsWatchlist ? .watchlist : .service(store.selectedService) },
            set: { section in
                if let section {
                    store.show(section)
                }
            }
        )
    }
}

/// Thin progress bar shown along the top of a service's view while it loads.
private struct LoadingBar: View {
    let controller: ServiceWebController

    var body: some View {
        if controller.isLoading {
            ProgressView(value: controller.estimatedProgress)
                .progressViewStyle(.linear)
                .tint(controller.service.accentColor)
        }
    }
}
