import AppKit
import SwiftUI
import WebKit

struct ContentView: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore

    @AppStorage("lastSelectedService") private var lastSelectedService = StreamingService.netflix.rawValue
    @AppStorage("defaultStartService") private var defaultStartService = "home"
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @State private var focusMode = false
    @State private var playbackSidebarOpen = false
    @State private var playbackViewportPinned = false
    @AppStorage("automaticViewingMode") private var automaticViewing = true
    @State private var automaticModeDismissed = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var controlsHaveFocus = false
    @State private var pointerActive = true
    @State private var hideControls: Task<Void, Never>?
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    private var servicesInSidebar: [StreamingService] {
        let values = Set(visibleServices.split(separator: ",").map(String.init))
        return StreamingService.ordered(serviceOrder).filter { store.services.contains($0) && values.contains($0.rawValue) }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { usesPlaybackDrawer ? .detailOnly : columnVisibility },
            set: { if !usesPlaybackDrawer { columnVisibility = $0 } }
        )) {
            sidebar
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .overlay(alignment: .leading) {
            if usesPlaybackDrawer && playbackSidebarOpen {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack { Text("Navigation").font(.headline); Spacer(); Button { playbackSidebarOpen = false } label: { Image(systemName: "xmark").frame(width: 24, height: 24) }.buttonStyle(.plain).help("Close navigation").accessibilityLabel("Close navigation") }.padding(.horizontal, 16).frame(height: 44)
                        sidebar
                    }
                    .frame(width: 240).frame(maxHeight: .infinity)
                    .background(.regularMaterial)
                    .overlay(alignment: .trailing) { Divider() }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Playback navigation")
                    .onExitCommand { playbackSidebarOpen = false }
                    Color.clear.contentShape(Rectangle()).onTapGesture { playbackSidebarOpen = false }.accessibilityHidden(true)
                }
            }
        }
        .toolbar(.hidden, for: .windowToolbar)
        .background(ViewingWindowMode(mini: store.miniPlayer))
        .sheet(isPresented: Binding(get: { store.showsSources }, set: { store.showsSources = $0 })) { SourcesView(store: store) }
        .sheet(isPresented: Binding(get: { store.showsDiagnostics }, set: { store.showsDiagnostics = $0 })) { PlaybackDiagnostics(store: store) }
        .onChange(of: store.selectedService) { _, _ in automaticModeDismissed = false; focusMode = false; playbackSidebarOpen = false; playbackViewportPinned = store.activeVideo?.hasVideo == true }
        .onChange(of: usesPlaybackDrawer) { _, active in if !active { playbackSidebarOpen = false; playbackViewportPinned = false } }
        .onChange(of: store.selectedController.video.hasVideo) { _, hasVideo in
            if hasVideo { playbackViewportPinned = true }
            else { automaticModeDismissed = false }
        }
        .onChange(of: store.selectedController.video.ended) { _, ended in if ended { automaticModeDismissed = false } }
        .onDisappear { hideControls?.cancel(); store.flushHistory() }
        .background(.windowBackground)
        .onAppear {
            if defaultStartService == "home" { store.showHome() } else { store.restoreSelection(from: defaultStartService) }
            if !store.showsHome, !servicesInSidebar.contains(store.selectedService), let first = servicesInSidebar.first {
                store.select(first)
            }
        }
        .onChange(of: store.selectedService) { _, newValue in lastSelectedService = newValue.rawValue }
        .onChange(of: visibleServices) { _, _ in
            if !store.showsHome && !store.showsSearch && !store.showsWatchlist && !servicesInSidebar.contains(store.selectedService) { store.showHome() }
        }
        .background {
            Button("Toggle navigation", action: toggleSidebar)
                .keyboardShortcut("s", modifiers: .command)
                .hidden()
            Button("") { if isViewing { exitViewing() } else { focusMode = true } }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .hidden()
        }
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            Section("Library") {
                Label("Search", systemImage: "magnifyingglass").tag(AppSection.search)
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
            Section("Sources") {
                ForEach(servicesInSidebar) { service in
                    let controller = store.controller(for: service)
                    HStack(spacing: 9) {
                        ServiceBadge(service: service, size: 25)
                        Text(service.displayName)
                        Spacer(minLength: 2)
                        if controller.isLoading {
                            ProgressView().controlSize(.small).scaleEffect(0.7).accessibilityLabel("Loading \(service.displayName)")
                        }
                        if let index = StreamingService.ordered(serviceOrder).firstIndex(of: service), index < 9 {
                            Text("⌘\(index + 1)").font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        }
                    }
                    .tag(AppSection.service(service))
                }
                .onMove { source, destination in
                    var visible = servicesInSidebar
                    visible.move(fromOffsets: source, toOffset: destination)
                    let hidden = StreamingService.ordered(serviceOrder).filter { !visible.contains($0) }
                    serviceOrder = (visible + hidden).map(\.rawValue).joined(separator: ",")
                }
            }
            Section { Button { store.showsSources = true } label: { Label("Manage sources", systemImage: "plus.circle") }.buttonStyle(.plain) }

        }
        .listStyle(.sidebar)
        .padding(.top, 18)
        .navigationSplitViewColumnWidth(min: 185, ideal: 220, max: 280)
    }

    @ViewBuilder private var detail: some View {
        if store.showsSearch {
            LibrarySearch(store: store, favorites: favorites, catalog: catalog)
        } else if store.showsWatchlist {
            WatchlistView(favorites: favorites) { item in store.open(item.url, in: item.service) }
        } else if store.showsHome {
            LibraryHome(store: store, favorites: favorites, catalog: catalog)
        } else {
            let controller = store.selectedController
            WebViewContainer(webView: store.webView(for: store.selectedService))
                .id(store.selectedService)
                .navigationTitle(controller.title)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !isViewing { browsingHeader }
                }
                .overlay(alignment: .bottom) {
                    if controller.video.hasVideo && (isViewing || store.selectedService.isViewingPage(controller.video.pageURL ?? controller.currentURL, video: controller.video)) && (pointerActive || controlsHaveFocus || voiceOver || !controller.video.playing) {
                        PlaybackControls(store: store, onToggleSidebar: toggleSidebar, onExitViewing: { if isViewing { exitViewing() } else { focusMode = true } }, isViewing: isViewing, sidebarVisible: usesPlaybackDrawer && playbackSidebarOpen, onFocusChanged: { controlsHaveFocus = $0 })
                            .frame(maxWidth: 760).clipShape(.rect(cornerRadius: 12)).padding(16)
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if let message = controller.commandMessage {
                        HStack { Text(message).font(.callout); Spacer(); Button("Dismiss") { controller.dismissMessage() } }
                            .padding(12).background(.regularMaterial)
                    }
                }
                .onContinuousHover { phase in
                    switch phase {
                    case .active:
                        pointerActive = true
                        hideControls?.cancel()
                        hideControls = Task { @MainActor in
                            try? await Task.sleep(for: .seconds(3))
                            if !Task.isCancelled { pointerActive = false }
                        }
                    case .ended: break
                    }
                }
        }
    }

    /// While a video is loaded, navigation must not resize the provider's viewport.
    private var usesPlaybackDrawer: Bool { store.activeVideo.map { playbackViewportPinned || $0.hasVideo } ?? false }

    private func toggleSidebar() {
        if usesPlaybackDrawer { playbackSidebarOpen.toggle() }
        else { columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly }
    }

    private var isViewing: Bool {
        guard !store.showsHome && !store.showsWatchlist && !store.showsSearch else { return false }
        return store.miniPlayer || focusMode || (automaticViewing && !automaticModeDismissed && store.selectedService.isViewingPage(store.selectedController.video.pageURL ?? store.selectedController.currentURL, video: store.selectedController.video) && !store.selectedController.video.ended)
    }

    private func exitViewing() {
        focusMode = false; automaticModeDismissed = true; store.miniPlayer = false; pointerActive = true
    }

    private var browsingHeader: some View {
        HStack(spacing: 10) {
            Button(action: toggleSidebar) { Image(systemName: "sidebar.left").frame(width: 24, height: 24) }.help("Toggle navigation").accessibilityLabel("Toggle navigation")
            Button { store.goBack() } label: { Image(systemName: "chevron.left").frame(width: 24, height: 24) }.disabled(!store.selectedController.canGoBack).help("Back")
            Button { store.goForward() } label: { Image(systemName: "chevron.right").frame(width: 24, height: 24) }.disabled(!store.selectedController.canGoForward).help("Forward")
            Text(store.selectedService.displayName).font(.callout.weight(.medium)).lineLimit(1)
            Spacer()
            if store.selectedController.isLoading { ProgressView().controlSize(.small) }
            Button { store.showSearch() } label: { Image(systemName: "magnifyingglass").frame(width: 24, height: 24) }.help("Search")
            Menu {
                Button("Save to Watchlist") { store.addCurrentPageToWatchlist(favorites) }
                Button("Playback quality…") { store.showsDiagnostics = true }
                Button("Reload") { store.reload() }
                Button("Open in Safari") { store.openCurrentInSafari() }
            } label: { Image(systemName: "ellipsis.circle").frame(width: 24, height: 24) }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Source options")
        }.buttonStyle(.borderless).padding(.horizontal, 12).frame(height: 40).background(.bar)
    }

    private var sidebarSelection: Binding<AppSection?> {
        Binding(get: { store.showsSearch ? .search : (store.showsWatchlist ? .watchlist : (store.showsHome ? .home : .service(store.selectedService))) }, set: { section in
            guard let section else { return }
            playbackSidebarOpen = false
            store.show(section)
        })
    }
}

struct ServiceBadge: View {
    let service: StreamingService
    var size: CGFloat = 34
    var body: some View {
        Group {
            if let icon = service.iconImage {
                Image(nsImage: icon).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: service == .jiohotstar && size > 48 ? size * 0.45 : size,
                           height: service == .jiohotstar && size > 48 ? size * 0.45 : size)
                    .frame(width: size, height: size)
                    .background(service.accentColor, in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.7))
                    .shadow(color: .black.opacity(size >= 64 ? 0.16 : 0.09), radius: size >= 64 ? 7 : 2, y: size >= 64 ? 3 : 1)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).fill(service.accentColor)
                    Image(systemName: service.symbolName).font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white)
                }.overlay(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).strokeBorder(.white.opacity(0.2), lineWidth: 0.7))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}
