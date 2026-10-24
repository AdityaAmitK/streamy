import AppKit
import SwiftUI
import WebKit

struct ContentView: View {
    let store: WebViewStore
    let favorites: FavoritesStore

    @AppStorage("lastSelectedService") private var lastSelectedService = StreamingService.netflix.rawValue
    @AppStorage("defaultStartService") private var defaultStartService = StreamingService.netflix.rawValue
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @State private var focusMode = false
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    private var servicesInSidebar: [StreamingService] {
        let values = Set(visibleServices.split(separator: ",").map(String.init))
        return StreamingService.allCases.filter { values.contains($0.rawValue) }
    }

    var body: some View {
        Group {
            if focusMode {
                detail
            } else {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    sidebar
                } detail: {
                    detail
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .toolbar { toolbarContent }
        .toolbar(focusMode ? .hidden : .visible, for: .windowToolbar)
        .background(.windowBackground)
        .onAppear {
            store.restoreSelection(from: defaultStartService)
            if !servicesInSidebar.contains(store.selectedService), let first = servicesInSidebar.first {
                store.select(first)
            }
        }
        .onChange(of: store.selectedService) { _, newValue in lastSelectedService = newValue.rawValue }
        .onChange(of: visibleServices) { _, _ in
            if !servicesInSidebar.contains(store.selectedService), let first = servicesInSidebar.first { store.select(first) }
        }
        .background {
            Button("") { columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .hidden()
            Button("") { focusMode.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .hidden()
        }
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            Section("Services") {
                ForEach(servicesInSidebar) { service in
                    let controller = store.controller(for: service)
                    HStack(spacing: 9) {
                        ServiceBadge(service: service, size: 25)
                        Text(service.displayName)
                        Spacer(minLength: 2)
                        if controller.isLoading {
                            ProgressView().controlSize(.small).scaleEffect(0.7).accessibilityLabel("Loading \(service.displayName)")
                        }
                        if let index = StreamingService.allCases.firstIndex(of: service) {
                            Text("⌘\(index + 1)").font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        }
                    }
                    .tag(AppSection.service(service))
                }
            }
            Section("Library") {
                Label("Home", systemImage: "rectangle.grid.2x2.fill").tag(AppSection.home)
                HStack {
                    Label("Watchlist", systemImage: "bookmark.fill")
                    Spacer()
                    if !favorites.items.isEmpty {
                        Text(favorites.items.count, format: .number)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                    }
                }.tag(AppSection.watchlist)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 185, ideal: 220, max: 280)
    }

    @ViewBuilder private var detail: some View {
        if store.showsWatchlist {
            WatchlistView(favorites: favorites) { item in store.open(item.url, in: item.service) }
        } else if store.showsHome {
            HomeDashboard(favorites: favorites, onOpenService: store.select, onOpenItem: { store.open($0.url, in: $0.service) })
        } else {
            let controller = store.selectedController
            WebViewContainer(webView: store.webView(for: store.selectedService))
                .id(store.selectedService)
                .ignoresSafeArea(edges: .top)
                .overlay(alignment: .top) { LoadingBar(controller: controller) }
                .navigationTitle(controller.title)
                .toolbar { ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(controller.service.displayName).font(.caption).foregroundStyle(.secondary)
                        Text(controller.title).font(.headline).lineLimit(1)
                    }.accessibilityElement(children: .combine)
                } }
        }
    }

    private var showingHome: Bool { store.showsHome }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { store.goBack() } label: { Image(systemName: "chevron.backward") }.help("Back").accessibilityLabel("Back").disabled(store.showsWatchlist || showingHome || !store.selectedController.canGoBack)
            Button { store.goForward() } label: { Image(systemName: "chevron.forward") }.help("Forward").accessibilityLabel("Forward").disabled(store.showsWatchlist || showingHome || !store.selectedController.canGoForward)
            Button { store.reload() } label: { Image(systemName: "arrow.clockwise") }.help("Reload").accessibilityLabel("Reload").disabled(store.showsWatchlist || showingHome)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if !store.showsWatchlist && !showingHome {
                let saved = favorites.contains(url: store.selectedController.currentURL)
                Button { if saved { if let item = favorites.items.first(where: { $0.url == store.selectedController.currentURL }) { favorites.remove(id: item.id) } } else { store.addCurrentPageToWatchlist(favorites) } } label: { Image(systemName: saved ? "star.fill" : "star") }
                    .help(saved ? "Remove from Watchlist" : "Add to Watchlist").accessibilityLabel(saved ? "Remove from Watchlist" : "Add to Watchlist")
                ShareLink(item: store.selectedController.currentURL) { Image(systemName: "square.and.arrow.up") }.help("Share").accessibilityLabel("Share")
                Button { store.openCurrentInSafari() } label: { Image(systemName: "safari") }.help("Open in Safari").accessibilityLabel("Open in Safari")
            }
            Button { focusMode.toggle() } label: { Image(systemName: focusMode ? "arrow.down.right.and.arrow.up.left" : "viewfinder") }
                .help(focusMode ? "Exit Focus Mode" : "Focus Mode").accessibilityLabel(focusMode ? "Exit Focus Mode" : "Focus Mode")
        }
    }

    private var sidebarSelection: Binding<AppSection?> {
        Binding(get: { store.showsWatchlist ? .watchlist : (store.showsHome ? .home : .service(store.selectedService)) }, set: { section in
            guard let section else { return }
            store.show(section)
        })
    }
}

struct ServiceBadge: View {
    let service: StreamingService
    var size: CGFloat = 34
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LinearGradient(colors: [service.accentColor.opacity(0.88), service.accentColor.opacity(0.48)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: service.symbolName).font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white)
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct HomeDashboard: View {
    let favorites: FavoritesStore
    let onOpenService: (StreamingService) -> Void
    let onOpenItem: (FavoriteItem) -> Void
    private let columns = [GridItem(.adaptive(minimum: 210), spacing: 16)]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your screen, your way.").font(.largeTitle.bold())
                    Text("Pick up where you left off across your streaming services.").font(.title3).foregroundStyle(.secondary)
                }.padding(.top, 28)
                VStack(alignment: .leading, spacing: 14) {
                    Text("Services").font(.title2.bold())
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(StreamingService.allCases) { service in
                            Button { onOpenService(service) } label: {
                                VStack(alignment: .leading, spacing: 20) {
                                    ServiceBadge(service: service, size: 44)
                                    HStack { VStack(alignment: .leading, spacing: 3) { Text(service.displayName).font(.title3.bold()); Text("Open service").font(.subheadline).foregroundStyle(.white.opacity(0.75)) }; Spacer(); Image(systemName: "arrow.up.right").font(.headline) }
                                }.foregroundStyle(.white).padding(20).frame(maxWidth: .infinity, minHeight: 140, alignment: .leading)
                                    .background(LinearGradient(colors: [service.accentColor, service.accentColor.opacity(0.55), Color.black.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                            }.buttonStyle(.plain)
                        }
                    }
                }
                if !favorites.items.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Recently saved").font(.title2.bold())
                        ScrollView(.horizontal) {
                            HStack(spacing: 14) {
                                ForEach(favorites.items.prefix(8)) { item in
                                    Button { onOpenItem(item) } label: {
                                        VStack(alignment: .leading, spacing: 12) {
                                            ServiceBadge(service: item.service, size: 38)
                                            Text(item.title).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                                            Text(item.service.displayName).font(.caption).foregroundStyle(.secondary)
                                        }.padding(16).frame(width: 190, height: 150, alignment: .leading)
                                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    }.buttonStyle(.plain)
                                }
                            }
                        }.scrollIndicators(.hidden)
                    }
                }
            }.padding(.horizontal, 30).padding(.bottom, 30)
        }.background(.windowBackground).navigationTitle("Home")
    }
}

private struct LoadingBar: View {
    let controller: ServiceWebController
    var body: some View {
        if controller.isLoading {
            ProgressView(value: controller.estimatedProgress).progressViewStyle(.linear).tint(controller.service.accentColor)
                .frame(height: 2).background(.clear).accessibilityLabel("Loading \(controller.service.displayName)")
        }
    }
}
