import AppKit
import SwiftUI
import WebKit

struct ContentView: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore

    @AppStorage("lastSelectedService") private var lastSelectedService = StreamingService.netflix.rawValue
    @AppStorage("defaultStartService") private var defaultStartService = "lastSession"
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @State private var focusMode = false
    @State private var playbackSidebarOpen = false
    @State private var playbackViewportPinned = false
    @AppStorage("automaticViewingMode") private var automaticViewing = true
    @State private var automaticModeDismissed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            HSplitView {
                detail.frame(minWidth: 320)
                if let service = store.companionService, !store.companionDetached {
                    WatchalongPane(controller: store.controller(for: service), onClose: { store.endWatchalong() }) {
                        WatchalongMenu(store: store)
                    }
                    .frame(minWidth: 320, idealWidth: 440)
                }
            }
            .frame(minWidth: store.companionService != nil && !store.companionDetached ? 680 : 320)
        }
        .navigationSplitViewStyle(.balanced)
        .overlay(alignment: .leading) {
            if playbackSidebarOpen && (usesPlaybackDrawer || columnVisibility == .detailOnly) {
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
        .overlay(alignment: .leading) {
            if (usesPlaybackDrawer || columnVisibility == .detailOnly) && !playbackSidebarOpen {
                Button { playbackSidebarOpen = true } label: {
                    Image(systemName: "sidebar.left")
                        .frame(width: 26, height: 64)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .help("Show navigation (⌘S)")
                .accessibilityLabel("Show navigation")
                .onHover { hovering in if hovering { playbackSidebarOpen = true } }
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
            if defaultStartService == "lastSession" { store.restoreLastSession() }
            else if defaultStartService == "home" { store.showHome() }
            else { store.restoreSelection(from: defaultStartService) }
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
                Label("Watchlist", systemImage: "bookmark.fill")
                    .badge(favorites.unwatchedCount)
                    .tag(AppSection.watchlist)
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
                                .accessibilityHidden(true)
                        }
                    }
                    .tag(AppSection.service(service))
                    .help(service.prefersSafari ? "\(service.displayName) opens in Safari" : service.displayName)
                }
                .onMove { source, destination in
                    var visible = servicesInSidebar
                    visible.move(fromOffsets: source, toOffset: destination)
                    let hidden = StreamingService.ordered(serviceOrder).filter { !visible.contains($0) }
                    serviceOrder = (visible + hidden).map(\.rawValue).joined(separator: ",")
                }
            }
            Section {
                Button { store.showsSources = true } label: { Label("Manage Sources…", systemImage: "slider.horizontal.3") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }

        }
        .listStyle(.sidebar)
        .padding(.top, 18)
        .navigationSplitViewColumnWidth(min: 185, ideal: 220, max: 280)
    }

    @ViewBuilder private var detail: some View {
        if store.showsSearch {
            LibrarySearch(store: store, favorites: favorites, catalog: catalog, onToggleSidebar: toggleSidebar)
        } else if store.showsWatchlist {
            WatchlistView(favorites: favorites, history: store.history) { item in store.open(item.url, in: item.service) }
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
                    let showsControls = controller.video.hasVideo && (isViewing || store.selectedService.isViewingPage(controller.video.pageURL ?? controller.currentURL, video: controller.video)) && (pointerActive || controlsHaveFocus || voiceOver || !controller.video.playing)
                    // Only the overlay animates; the web view underneath is never resized or moved.
                    ZStack {
                        if showsControls {
                            PlaybackControls(store: store, onToggleSidebar: toggleSidebar, onExitViewing: { if isViewing { exitViewing() } else { focusMode = true } }, isViewing: isViewing, sidebarVisible: usesPlaybackDrawer && playbackSidebarOpen, onFocusChanged: { controlsHaveFocus = $0 })
                                .frame(maxWidth: 780)
                                .padding(.horizontal, 20).padding(.bottom, 18)
                                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 6)))
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showsControls)
                }
                .overlay(alignment: .top) {
                    if let message = controller.commandMessage {
                        HStack(spacing: 10) {
                            Image(systemName: "info.circle").foregroundStyle(.secondary)
                            Text(message).font(.callout).lineLimit(3)
                            Button { controller.dismissMessage() } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)) }
                                .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss message")
                        }
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                        // The overlay spans the browsing header's inset, so clear its 38pt height.
                        .padding(.top, isViewing ? 14 : 48).padding(.horizontal, 20)
                        .frame(maxWidth: 640)
                        .transition(.opacity)
                    }
                }
                .overlay(alignment: .center) {
                    if controller.playbackIssue != nil || controller.isRecovering {
                        PlaybackRecoveryBanner(controller: controller, onOpenInSafari: { store.openCurrentInSafari() }).padding(20)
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
        else { playbackSidebarOpen = false; columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly }
    }

    private var isViewing: Bool {
        guard !store.showsHome && !store.showsWatchlist && !store.showsSearch else { return false }
        return store.miniPlayer || focusMode || (automaticViewing && !automaticModeDismissed && store.selectedService.isViewingPage(store.selectedController.video.pageURL ?? store.selectedController.currentURL, video: store.selectedController.video) && !store.selectedController.video.ended)
    }

    private func exitViewing() {
        focusMode = false; automaticModeDismissed = true; store.miniPlayer = false; pointerActive = true
    }

    private var browsingHeader: some View {
        let controller = store.selectedController
        let saved = favorites.contains(url: controller.currentURL)
        return HStack(spacing: 6) {
            headerButton("sidebar.left", "Toggle Navigation", action: toggleSidebar)
            headerButton("chevron.left", "Back") { store.goBack() }.disabled(!controller.canGoBack)
            headerButton("chevron.right", "Forward") { store.goForward() }.disabled(!controller.canGoForward)
            HStack(spacing: 7) {
                ServiceBadge(service: store.selectedService, size: 16)
                Text(store.selectedService.displayName).font(.callout.weight(.semibold)).lineLimit(1)
                if controller.isLoading { ProgressView().controlSize(.mini).accessibilityLabel("Loading") }
            }
            .padding(.leading, 6)
            Spacer(minLength: 8)
            headerButton(saved ? "bookmark.fill" : "bookmark", saved ? "Remove from Watchlist" : "Save to Watchlist") {
                if let item = favorites.items.first(where: { $0.url.absoluteString == controller.currentURL.absoluteString }) { favorites.remove(id: item.id) }
                else { store.addCurrentPageToWatchlist(favorites) }
            }
            headerButton("magnifyingglass", "Search Titles") { store.showSearch() }
            Menu {
                Button("Reload") { store.reload() }
                Button("Copy Link") { store.copyCurrentLink() }
                Button("Open in Safari") { store.openCurrentInSafari() }
                Divider()
                WatchalongMenu(store: store)
                Button("Playback Quality…") { store.showsDiagnostics = true }
            } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 26) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More").accessibilityLabel("Source options")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).frame(height: 38)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func headerButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 26) }
            .help(label).accessibilityLabel(label)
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
