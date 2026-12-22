import AppKit
import SwiftUI
import WebKit

private final class PlaybackMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(performAction), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func performAction() { handler() }
}

private struct MusicModeView: View {
    let store: WebViewStore
    @State private var seeking = false
    @State private var seekPosition = 0.0
    private var video: VideoState { store.selectedController.video }

    var body: some View {
        ZStack {
            Color.black
                .overlay { CachedImage(url: video.artwork) { Color.clear }.blur(radius: 80).opacity(0.5) }
                .overlay { Color.black.opacity(0.25) }
                .clipped()
            VStack(spacing: 18) {
                Spacer(minLength: 0)
                CachedImage(url: video.artwork) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 18).fill(.white.opacity(0.08))
                        Image(systemName: "music.note").font(.system(size: 64)).foregroundStyle(.white.opacity(0.6))
                    }
                }
                .frame(width: 280, height: 280)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
                VStack(spacing: 4) {
                    Text(video.pageTitle.isEmpty ? store.selectedController.title : video.pageTitle)
                        .font(.title2.weight(.semibold)).lineLimit(3).minimumScaleFactor(0.8).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(store.selectedService.displayName).font(.callout).foregroundStyle(.white.opacity(0.7))
                }
                .padding(.top, 6)
                if !video.isLive && video.duration > 0 {
                    VStack(spacing: 4) {
                        Slider(value: Binding(get: { seeking ? seekPosition : min(video.position, video.duration) }, set: { value in
                            if seeking { seekPosition = value } else { store.playbackCommand("position", value: value) }
                        }), in: 0...max(video.duration, 1)) { editing in
                            seeking = editing
                            if !editing { store.playbackCommand("position", value: seekPosition) }
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Playback position")
                        HStack {
                            Text(Self.format(seeking ? seekPosition : video.position))
                            Spacer()
                            Text("-" + Self.format(max(0, video.duration - (seeking ? seekPosition : video.position))))
                        }
                        .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                    }
                }
                HStack(spacing: 36) {
                    Button { store.playbackCommand("seek", value: -10) } label: { Image(systemName: "gobackward.10").font(.title2) }
                        .help("Back 10 seconds").accessibilityLabel("Back 10 seconds")
                    Button { store.playbackCommand("toggle") } label: {
                        Image(systemName: video.playing ? "pause.fill" : "play.fill").font(.system(size: 34))
                            .contentTransition(.symbolEffect(.replace)).frame(width: 44, height: 44)
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    .help(video.playing ? "Pause" : "Play").accessibilityLabel(video.playing ? "Pause" : "Play")
                    Button { store.playbackCommand("seek", value: 10) } label: { Image(systemName: "goforward.10").font(.title2) }
                        .help("Forward 10 seconds").accessibilityLabel("Forward 10 seconds")
                }
                .buttonStyle(PressableButtonStyle())
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 420)
            .padding(32)
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .overlay(alignment: .top) {
            HStack {
                Button("Back to Video", systemImage: "chevron.left") { store.musicMode = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Play in Background", systemImage: "speaker.wave.2") { NSApp.hide(nil) }
                    .help("Hide Streamy and keep listening")
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 20).padding(.top, 40)
        }
    }

    private static func format(_ seconds: Double) -> String {
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(max(0, seconds.rounded(.down))).formatted(.time(pattern: pattern))
    }
}

/// Sidebar section titles with stronger contrast than the system default.
private struct SidebarHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// An indeterminate hairline shown while a source page loads.
/// Uses `TimelineView` instead of `withAnimation(.repeatForever)` so macOS SwiftUI never leaks a
/// repeating `CATransaction` onto the underlying `WebViewContainer` / `WKWebView` frame.
private struct LoadingBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        if reduceMotion {
            Rectangle().fill(Color.accentColor.opacity(0.6)).frame(height: 2).accessibilityLabel("Loading")
        } else { sweep }
    }
    private var sweep: some View {
        TimelineView(.animation) { context in
            let progress = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.1) / 1.1
            GeometryReader { geometry in
                let barWidth = geometry.size.width * 0.3
                let offset = -barWidth + (geometry.size.width + barWidth) * progress
                Capsule().fill(Color.accentColor)
                    .frame(width: barWidth, height: 2)
                    .offset(x: offset)
            }
        }
        .frame(height: 2)
        .clipped()
        .accessibilityLabel("Loading")
    }
}

/// Compact transport for the mini-player, where the video covers the provider's own controls.
/// Appears while the pointer moves over the player and fades after a short pause.
private struct MiniPlayerControls: View {
    let store: WebViewStore
    @State private var visible = true
    @State private var hideTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var video: VideoState { store.selectedController.video }

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .allowsHitTesting(false)
            .overlay(alignment: .bottom) {
                if visible {
                    HStack(spacing: 18) {
                        button("gobackward.10", "Back 10 seconds") { store.playbackCommand("seek", value: -10) }
                        Button { store.playbackCommand("toggle") } label: {
                            Image(systemName: video.playing ? "pause.fill" : "play.fill").font(.title2)
                                .contentTransition(.symbolEffect(.replace)).frame(width: 34, height: 34)
                        }
                        .help(video.playing ? "Pause" : "Play").accessibilityLabel(video.playing ? "Pause" : "Play")
                        button("goforward.10", "Forward 10 seconds") { store.playbackCommand("seek", value: 10) }
                        Divider().frame(height: 20)
                        button(video.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", video.muted ? "Unmute" : "Mute") { store.playbackCommand("mute") }
                        button("arrow.up.left.and.arrow.down.right", "Exit Mini-player") { store.toggleMiniPlayer() }
                    }
                    .buttonStyle(PressableButtonStyle())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .environment(\.colorScheme, .dark)
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
                    .padding(.bottom, 44)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
                    .onHover { inside in if inside { hideTask?.cancel() } else { scheduleHide() } }
                }
            }
            .background {
                // Tracks the pointer without taking clicks from the video.
                PointerTracker { reveal() }
            }
            .animation(.easeOut(duration: 0.2), value: visible)
            .onAppear(perform: reveal)
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.body.weight(.semibold)).frame(width: 28, height: 28).contentShape(Rectangle()) }
            .help(label).accessibilityLabel(label)
    }

    private func reveal() {
        visible = true
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { visible = false }
        }
    }
}

/// Reports pointer movement over its area while letting every click pass through.
private struct PointerTracker: NSViewRepresentable {
    let onMove: () -> Void
    func makeNSView(context: Context) -> TrackingView { TrackingView(onMove: onMove) }
    func updateNSView(_ view: TrackingView, context: Context) { view.onMove = onMove }
    final class TrackingView: NSView {
        var onMove: () -> Void
        init(onMove: @escaping () -> Void) { self.onMove = onMove; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }
        override func mouseMoved(with event: NSEvent) { onMove() }
        override func mouseEntered(with event: NSEvent) { onMove() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct ContentView: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore
    var restoresSession = true

    @AppStorage("lastSelectedService") private var lastSelectedService = StreamingService.netflix.rawValue
    @AppStorage("defaultStartService") private var defaultStartService = "lastSession"
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @State private var focusMode = false
    @State private var sidebarOpen = false
    @AppStorage("sidebarPinned") private var sidebarPinned = true
    @AppStorage("viewingHintShown") private var viewingHintShown = false
    @State private var windowWidth: CGFloat = 1280
    @State private var partyHandlerID = UUID().uuidString
    @AppStorage("automaticViewingMode") private var automaticViewing = true

    private var servicesInSidebar: [StreamingService] {
        let values = Set(visibleServices.split(separator: ",").map(String.init))
        return StreamingService.ordered(serviceOrder).filter { store.services.contains($0) && values.contains($0.rawValue) }
    }

    /// The sidebar docks beside content on wide windows (including a half-screen tile), except while watching.
    private var canPinSidebar: Bool { windowWidth >= 820 && !isViewing && !store.miniPlayer }
    private var showsPinnedSidebar: Bool { sidebarPinned && canPinSidebar }

    var body: some View {
        HStack(spacing: 0) {
            if showsPinnedSidebar {
                sidebar
                    .safeAreaPadding(.top, 30)
                    .frame(width: 212)
                    .background(.thinMaterial)
                    .transition(.move(edge: .leading))
                Divider()
            }
            HSplitView {
                detail.frame(minWidth: 320)
                if let service = store.companionService, !store.companionDetached {
                    WatchalongPane(controller: store.controller(for: service), onClose: { store.endWatchalong() }) {
                        WatchalongMenu(store: store)
                    }
                    .frame(minWidth: 320, idealWidth: 440)
                }
                if WatchPartyStore.shared.isPresented {
                    let controller = store.selectedController
                    WatchPartyView(
                        store: WatchPartyStore.shared,
                        currentTitle: store.showsLibrary ? "" : (controller.video.pageTitle.isEmpty ? controller.title : controller.video.pageTitle),
                        currentURL: store.showsLibrary ? nil : controller.currentURL,
                        currentService: store.showsLibrary ? nil : store.selectedService,
                        currentPosition: controller.video.position,
                        currentPlaying: controller.video.playing,
                        onClose: { WatchPartyStore.shared.isPresented = false }
                    )
                    .frame(minWidth: 300, idealWidth: 340, maxWidth: 440)
                    .background(.windowBackground)
                }
            }
        }
        .animation(.snappy(duration: 0.22), value: showsPinnedSidebar)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
        .frame(minWidth: store.companionService != nil && !store.companionDetached ? 680 : 320)
        .overlay(alignment: .leading) {
            if sidebarOpen {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack { Spacer(); Button { sidebarOpen = false } label: { Image(systemName: "xmark").frame(width: 24, height: 24) }.buttonStyle(.plain).help("Close navigation").accessibilityLabel("Close navigation") }.padding(.horizontal, 16).frame(height: 44)
                        sidebar.padding(.top, 8)
                    }
                    .frame(width: 240).frame(maxHeight: .infinity)
                    .background(.regularMaterial)
                    .overlay(alignment: .trailing) { Divider() }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Navigation")
                    .onExitCommand { sidebarOpen = false }
                    Color.clear.contentShape(Rectangle()).onTapGesture { sidebarOpen = false }.accessibilityHidden(true)
                }
            }
        }
        .toolbar(.hidden, for: .windowToolbar)
        .background(ViewingWindowMode(mini: store.miniPlayer))
        .sheet(isPresented: Binding(get: { store.showsSources }, set: { store.showsSources = $0 })) { SourcesView(store: store) }
        .sheet(isPresented: Binding(get: { store.showsDiagnostics }, set: { store.showsDiagnostics = $0 })) { PlaybackDiagnostics(store: store) }
        .sheet(isPresented: Binding(get: { store.showsShortcuts }, set: { store.showsShortcuts = $0 })) { ShortcutsView() }
        .onChange(of: store.selectedService) { _, _ in focusMode = false; sidebarOpen = false }
        .onChange(of: store.miniPlayer) { _, mini in if mini { sidebarOpen = false } }
        // When watching ends with the sidebar pinned, the docked sidebar replaces the drawer instead of doubling it.
        .onChange(of: showsPinnedSidebar) { _, pinned in if pinned { sidebarOpen = false } }
        .onChange(of: isViewing) { _, viewing in
            // Viewing mode hides the sidebar; say once how to bring back navigation.
            guard viewing, !viewingHintShown, !store.miniPlayer, sidebarPinned else { return }
            viewingHintShown = true
            store.selectedController.showMessage("Viewing mode hides the sidebar. Press ⌘S to bring back navigation. ⌘/ lists every shortcut.")
        }
        .onDisappear {
            store.flushHistory()
            WatchPartyStore.shared.unregisterPlaybackHandler(id: partyHandlerID)
        }
        .background(.windowBackground)
        .onAppear {
            store.beginWindowSession(restoresSession: restoresSession, startService: defaultStartService, visibleServices: servicesInSidebar)
            store.watchPartySourceID = partyHandlerID
            WatchPartyStore.shared.registerPlaybackHandler(
                id: partyHandlerID,
                open: { url, service in
                    guard url.scheme?.lowercased() == "https" else { return }
                    if let service, let host = url.host, service.owns(host: host) {
                        store.open(url, in: service)
                    } else if let detected = LinkHandoff.service(for: url) {
                        store.open(url, in: detected)
                    }
                },
                apply: { playing, position, rate in
                    let controller = store.selectedController
                    guard controller.video.hasVideo,
                          WatchPartyStore.shared.matchesPartyMedia(controller.video.pageURL ?? controller.currentURL) else { return false }
                    let needsSeek = !controller.video.isLive && abs(controller.video.position - position) > 1.2
                    let seekDeferred = needsSeek && controller.video.seekableEnd == nil
                    store.syncWatchPartyPlayback(
                        playing: playing,
                        position: position,
                        rate: rate > 0 ? rate : 1.0,
                        isLive: controller.video.isLive
                    )
                    return !seekDeferred
                }
            )
        }
        .onChange(of: store.selectedService) { _, newValue in lastSelectedService = newValue.rawValue }
        .onChange(of: visibleServices) { _, _ in
            if !store.showsLibrary && !servicesInSidebar.contains(store.selectedService) { store.showHome() }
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
            Section {
                Label("Home", systemImage: "house.fill").tag(AppSection.home)
                Label("Search", systemImage: "magnifyingglass").tag(AppSection.search)
                Label("Watchlist", systemImage: "bookmark.fill")
                    .badge(favorites.unwatchedCount)
                    .tag(AppSection.watchlist)
                Label("History", systemImage: "clock.arrow.circlepath").tag(AppSection.history)
            } header: { SidebarHeader("Library") }
            Section {
                ForEach(servicesInSidebar) { service in
                    let controller = store.existingController(for: service)
                    HStack(spacing: 9) {
                        ServiceBadge(service: service, size: 25)
                        Text(service.displayName)
                        Spacer(minLength: 2)
                        if controller?.isLoading == true {
                            ProgressView().controlSize(.small).scaleEffect(0.7).accessibilityLabel("Loading \(service.displayName)")
                        }
                        if let index = StreamingService.ordered(serviceOrder).firstIndex(of: service), index < 9 {
                            Text("⌘\(index + 1)").font(.caption.monospaced()).foregroundStyle(.secondary)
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
            } header: { SidebarHeader("Sources") }
            Section {
                Button { WatchPartyStore.shared.isPresented = true } label: {
                    HStack {
                        Label("Watch Party", systemImage: "person.2.wave.2.fill")
                        Spacer(minLength: 4)
                        if let code = WatchPartyStore.shared.party?.code {
                            Text(code)
                                .font(.caption2.monospaced().weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                        }
                    }
                }
                .buttonStyle(.plain)
                Button { store.showsSources = true } label: { Label("Manage Sources…", systemImage: "slider.horizontal.3") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }

        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private var detail: some View {
        if store.showsSearch {
            LibrarySearch(store: store, favorites: favorites, catalog: catalog, onToggleSidebar: toggleSidebar)
        } else if store.showsWatchlist {
            let currentController = store.existingController(for: store.selectedService)
            let openPage: (title: String, url: URL, service: StreamingService, artwork: URL?)? = currentController.flatMap { c in
                let url = c.currentURL
                guard url != c.service.homeURL else { return nil }
                return (c.title, url, c.service, c.video.artwork)
            }
            WatchlistView(favorites: favorites, history: store.history, onOpen: { item in store.open(item.url, in: item.service) },
                          onOpenURL: { url, service in store.open(url, in: service) },
                          currentPage: openPage,
                          onBrowse: { store.showHome() }, onSearch: { store.showSearch() })
        } else if store.showsHistory {
            HistoryView(store: store, favorites: favorites)
        } else if store.showsHome {
            LibraryHome(store: store, favorites: favorites, catalog: catalog, showsSourceShortcuts: !showsPinnedSidebar)
        } else if store.selectedController.usesPlayerHost {
            // The page plays in the Streamy Player window; this window keeps its library, status, and controls.
            let controller = store.selectedController
            PlayerHostPane(store: store, controller: controller)
                .id(store.selectedService)
                .navigationTitle(controller.title)
                .overlay(alignment: .top) { commandMessage(controller) }
                .animation(.snappy(duration: 0.25), value: controller.commandMessage)
                .overlay(alignment: .center) { recoveryBanner(controller) }
        } else {
            let controller = store.selectedController
            WebViewContainer(webView: store.webView(for: store.selectedService), contextMenu: playbackMenu)
                .id(store.selectedService)
                .transaction { $0.animation = nil }
                // Mini-player is edge to edge, like QuickTime; the window controls float over the video.
                .ignoresSafeArea(edges: store.miniPlayer ? .top : [])
                .background(store.miniPlayer ? Color.black : Color.clear)
                .overlay {
                    // A source's first page can take a moment; show what is happening instead of a blank page.
                    Group {
                        if !controller.hasPainted && !store.miniPlayer {
                            VStack(spacing: 16) {
                                ServiceBadge(service: controller.service, size: 64)
                                Text("Opening \(controller.service.displayName)…").font(.title3.weight(.medium))
                                ProgressView(value: max(0.08, controller.estimatedProgress)).frame(width: 180)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.windowBackground)
                            .transition(.opacity)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .animation(.easeOut(duration: 0.25), value: controller.hasPainted)
                }
                .overlay(alignment: .top) {
                    Group {
                        if controller.isLoading && controller.hasPainted && !store.miniPlayer { LoadingBar().transition(.opacity) }
                    }
                    .animation(.easeOut(duration: 0.2), value: controller.isLoading)
                }
                .navigationTitle(controller.title)
                .overlay {
                    if store.musicMode { MusicModeView(store: store) }
                    else if store.miniPlayer { MiniPlayerControls(store: store) }

                }
                .overlay(alignment: .top) { commandMessage(controller) }
                .animation(.snappy(duration: 0.25), value: controller.commandMessage)
                .overlay(alignment: .center) { recoveryBanner(controller) }
        }
    }

    @ViewBuilder private func commandMessage(_ controller: ServiceWebController) -> some View {
        if let message = controller.commandMessage {
            let confirmation = message.count <= 30
            HStack(spacing: 10) {
                Image(systemName: confirmation ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(confirmation ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                Text(message).font(.callout).lineLimit(3)
                if message.contains("Mini-player") && controller.abilities.hasVideo && !store.miniPlayer && !controller.usesPlayerHost {
                    Button("Use Mini-player") { controller.dismissMessage(); store.toggleMiniPlayer() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                Button { controller.dismissMessage() } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)) }
                    .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss message")
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.top, 14).padding(.horizontal, 20)
            .frame(maxWidth: 640)
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: message) {
                AccessibilityNotification.Announcement(message).post()
                // Confirmations clear quickly; longer guidance stays long enough to read.
                try? await Task.sleep(for: .seconds(confirmation ? 2.5 : 9))
                if controller.commandMessage == message { withAnimation(.easeOut(duration: 0.2)) { controller.dismissMessage() } }
            }
        }
    }

    @ViewBuilder private func recoveryBanner(_ controller: ServiceWebController) -> some View {
        if controller.playbackIssue != nil || controller.isRecovering {
            PlaybackRecoveryBanner(controller: controller, onOpenInSafari: { store.openCurrentInSafari() }).padding(20)
        }
    }

    private func playbackMenu(_ link: WebViewContainer.PageLink?) -> NSMenu {
        let menu = NSMenu()
        let video = store.selectedController.video
        func add(_ title: String, enabled: Bool = true, action: @escaping () -> Void) {
            let item = PlaybackMenuItem(title: title, action: action)
            item.isEnabled = enabled
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        add("Back", enabled: store.selectedController.canGoBack) { store.goBack() }
        add("Forward", enabled: store.selectedController.canGoForward) { store.goForward() }
        add("Reload") { store.reload() }
        add("Search Titles") { store.showSearch() }
        add("Copy Link") { store.copyCurrentLink() }
        let controller = store.selectedController
        // A right-clicked link to this source (a video card) is what the user means; elsewhere, the page itself.
        let clicked = link.flatMap { controller.service.owns(host: $0.url.host ?? "") ? $0 : nil }
        let partyTargetURL = clicked?.url ?? controller.currentURL
        let partyTargetTitle = (clicked?.title.isEmpty == false ? clicked?.title : nil)
            ?? (controller.video.pageTitle.isEmpty ? controller.title : controller.video.pageTitle)
        if WatchPartyStore.shared.isInParty {
            add("Add to Party Queue") {
                let artwork = clicked?.artwork?.absoluteString ?? controller.video.artwork?.absoluteString
                Task {
                    let added = await WatchPartyStore.shared.addToQueue(
                        title: partyTargetTitle,
                        mediaUrl: partyTargetURL.absoluteString,
                        service: controller.service,
                        posterUrl: artwork,
                        playNow: false
                    )
                    if added { controller.showMessage("Added to Watch Party queue") }
                }
            }
            add("Play This in Watch Party") {
                WatchPartyStore.shared.isPresented = true
                if clicked != nil { store.open(partyTargetURL, in: controller.service) }
                Task {
                    await WatchPartyStore.shared.syncPlayback(
                        isPlaying: clicked == nil ? controller.video.playing : false,
                        positionSec: clicked == nil ? controller.video.position : 0,
                        title: partyTargetTitle,
                        mediaUrl: partyTargetURL.absoluteString,
                        service: controller.service,
                        baseVersion: WatchPartyStore.shared.party?.stateVersion,
                        applyLocally: false
                    )
                }
            }
        } else {
            for room in WatchPartyStore.shared.savedRooms.prefix(3) {
                add("Add to \(room.name)") {
                    let artwork = clicked?.artwork?.absoluteString ?? controller.video.artwork?.absoluteString
                    Task {
                        let added = await WatchPartyStore.shared.addToQueue(
                            code: room.code,
                            title: partyTargetTitle,
                            mediaUrl: partyTargetURL.absoluteString,
                            service: controller.service,
                            posterUrl: artwork,
                            playNow: false
                        )
                        if added { controller.showMessage("Added to \(room.name)") }
                    }
                }
            }
            add("Start Watch Party") {
                WatchPartyStore.shared.isPresented = true
                if clicked != nil { store.open(partyTargetURL, in: controller.service) }
                Task {
                    await WatchPartyStore.shared.createParty(
                        name: partyTargetTitle,
                        title: partyTargetTitle,
                        mediaUrl: partyTargetURL.absoluteString,
                        service: controller.service,
                        positionSec: clicked == nil ? controller.video.position : 0,
                        isPlaying: clicked == nil ? controller.video.playing : false
                    )
                }
            }
        }
        let targetURL = clicked?.url ?? controller.currentURL
        let title = clicked?.title ?? controller.title
        let artwork = clicked.map(\.artwork) ?? controller.video.artwork
        let subject = clicked == nil ? "Current Page" : "Link"
        if let item = favorites.item(for: targetURL) {
            add("Remove \(subject) from Watchlist") { favorites.remove(id: item.id) }
        } else {
            add("Add \(subject) to Watchlist") {
                let added = favorites.add(title: title, service: controller.service, url: targetURL, artwork: artwork)
                controller.showMessage(added ? "Saved to Watchlist" : (favorites.lastError ?? "Already in your Watchlist"))
            }
        }
        let sharedLists = SharedWatchlistStore.shared.watchlists
        if !sharedLists.isEmpty {
            for list in sharedLists.prefix(4) {
                add("Add \(subject) to \(list.name)") {
                    Task {
                        if let res = await SharedWatchlistStore.shared.addItem(
                            watchlistID: list.id,
                            title: title,
                            url: targetURL,
                            service: controller.service,
                            posterURL: artwork
                        ) {
                            controller.showMessage(res.duplicate ? "Already in \(list.name)" : "Added to \(list.name)")
                        }
                    }
                }
            }
        }
        let otherDevices = DeviceDirectory.shared.others
        if !otherDevices.isEmpty {
            let playOn = NSMenu(title: "Play On")
            playOn.autoenablesItems = false
            for device in otherDevices {
                let deviceItem = PlaybackMenuItem(title: device.name) {
                    Task { @MainActor in
                        do {
                            try await PlayRequests.send(title: title, url: targetURL, to: device)
                            controller.showMessage("Sent to \(device.name)")
                        } catch {
                            let alert = NSAlert()
                            alert.messageText = "Couldn’t send to \(device.name)"
                            alert.informativeText = error.localizedDescription
                            alert.runModal()
                        }
                    }
                }
                deviceItem.image = NSImage(systemSymbolName: device.symbol, accessibilityDescription: nil)
                playOn.addItem(deviceItem)
            }
            let playOnItem = NSMenuItem(title: "Play On", action: nil, keyEquivalent: "")
            playOnItem.image = NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: nil)
            playOnItem.submenu = playOn
            menu.addItem(playOnItem)
        }
        menu.addItem(.separator())
        add(video.playing ? "Pause" : "Play", enabled: video.hasVideo) { store.playbackCommand("toggle") }
        add("Back 10 Seconds", enabled: video.hasVideo) { store.playbackCommand("seek", value: -10) }
        add("Forward 10 Seconds", enabled: video.hasVideo) { store.playbackCommand("seek", value: 10) }
        add(video.muted ? "Unmute" : "Mute", enabled: video.hasVideo) { store.playbackCommand("mute") }
        add(video.captionsEnabled ? "Hide Captions" : "Show Captions", enabled: video.hasCaptions) { store.playbackCommand("captions") }
        if video.isLive { add("Go Live", enabled: video.canGoLive) { store.playbackCommand("live") } }
        menu.addItem(.separator())
        add("Play in Background") { NSApp.hide(nil) }
        add("Music Mode", enabled: video.hasVideo && !video.inFullscreen && !store.fullscreenTransitioning) { store.musicMode = true }
        add(isViewing ? "Exit Viewing Mode" : "Enter Viewing Mode") { if isViewing { exitViewing() } else { focusMode = true } }
        add(store.miniPlayer ? "Exit Mini-player" : "Mini-player", enabled: video.hasVideo) { store.toggleMiniPlayer() }
        add("Picture in Picture", enabled: video.canPictureInPicture) { store.playbackCommand("pip") }
        add(video.inFullscreen ? "Exit Full Screen Video" : "Full Screen Video", enabled: (video.hasVideo || video.inFullscreen) && !store.fullscreenTransitioning) { store.toggleFullScreen() }
        add("Full Screen Window", enabled: !store.fullscreenTransitioning) { store.toggleWindowFullScreen() }
        add(store.selectedController.fillsVideo ? "Turn Off Zoom to Fill" : "Zoom to Fill", enabled: video.hasVideo) { store.setFillsVideo(!store.selectedController.fillsVideo) }
        let watchalong = NSMenu(title: "Watchalong")
        watchalong.autoenablesItems = false
        for service in store.services where store.canWatchalong(service) {
            watchalong.addItem(PlaybackMenuItem(title: service.displayName) { store.startWatchalong(service) })
        }
        if store.companionService != nil {
            watchalong.addItem(.separator())
            let move = PlaybackMenuItem(title: store.companionDetached ? "Return to Split View" : "Open in Separate Window") {
                if store.companionDetached { store.returnWatchalongToSplit() } else { store.detachWatchalong() }
            }
            move.isEnabled = store.canMoveWatchalong
            watchalong.addItem(move)
            watchalong.addItem(PlaybackMenuItem(title: "Close Watchalong") { store.endWatchalong() })
        }
        let watchalongItem = NSMenuItem(title: "Watchalong", action: nil, keyEquivalent: "")
        watchalongItem.submenu = watchalong
        menu.addItem(watchalongItem)
        menu.addItem(.separator())
        add("Retry Playback") { store.selectedController.retryPlayback() }
        if AdGuardBlocker.shared.isEnabled {
            let service = store.selectedController.service
            let blocking = AdGuardBlocker.shared.isSelected(service)
            add("\(blocking ? "Turn Off" : "Turn On") Ad Blocking for \(service.displayName)") { AdGuardBlocker.shared.setSelected(!blocking, for: service) }
        }
        add("Playback Quality…") { store.showsDiagnostics = true }
        add("Open in Safari") { store.openCurrentInSafari() }
        return menu
    }

    private func toggleSidebar() {
        if canPinSidebar { sidebarOpen = false; sidebarPinned.toggle() } else { sidebarOpen.toggle() }
    }

    /// Reads only stable state (never per-second playback progress), so the window does not re-render while video plays.
    private var isViewing: Bool {
        guard !store.showsLibrary else { return false }
        let controller = store.selectedController
        return store.miniPlayer || focusMode || (automaticViewing && controller.isWatching && !controller.viewingDismissed)
    }

    private func exitViewing() {
        focusMode = false; store.selectedController.dismissViewing(); store.miniPlayer = false
    }

    private var sidebarSelection: Binding<AppSection?> {
        Binding(get: { store.showsSearch ? .search : store.showsWatchlist ? .watchlist : store.showsHistory ? .history : store.showsHome ? .home : .service(store.selectedService) }, set: { section in
            guard let section else { return }
            sidebarOpen = false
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
                    .overlay(gloss)
                    .overlay(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.7))
                    .shadow(color: .black.opacity(size >= 64 ? 0.16 : 0.09), radius: size >= 64 ? 7 : 2, y: size >= 64 ? 3 : 1)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).fill(service.accentColor)
                    Image(systemName: service.symbolName).font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white)
                }
                .overlay(gloss)
                .overlay(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).strokeBorder(.white.opacity(0.2), lineWidth: 0.7))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }

    /// A top-lit highlight, so badges read as small lacquered tiles rather than flat squares.
    private var gloss: some View {
        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
            .fill(LinearGradient(stops: [.init(color: .white.opacity(0.22), location: 0), .init(color: .white.opacity(0.04), location: 0.5), .init(color: .black.opacity(0.08), location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .allowsHitTesting(false)
    }
}
