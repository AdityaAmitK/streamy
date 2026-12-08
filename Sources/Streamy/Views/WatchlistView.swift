import AppKit
import SwiftUI

struct WatchlistView: View {
    let favorites: FavoritesStore
    let history: PlaybackHistory
    let onOpen: (FavoriteItem) -> Void
    var onOpenURL: (URL, StreamingService) -> Void = { _, _ in }
    var currentPage: (title: String, url: URL, service: StreamingService, artwork: URL?)? = nil
    var onBrowse: () -> Void = {}
    var onSearch: () -> Void = {}
    @State private var shared = SharedWatchlistStore.shared
    @State private var showingNewList = false
    @State private var showingJoinList = false
    @State private var query = ""
    @State private var focusRequest = 0
    @State private var pageWidth: CGFloat = 0
    @AppStorage("watchlistSort") private var sort = WatchlistSort.recent
    @AppStorage("watchlistStatus") private var status = WatchlistStatus.all
    @AppStorage("watchlistSource") private var sourceID = ""
    private let columns = [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 18, alignment: .top)]

    private var source: StreamingService? { favorites.sources.first { $0.rawValue == sourceID } }
    private var visibleItems: [FavoriteItem] { favorites.items(matching: query, source: source, status: status, sort: sort) }
    private var filtersActive: Bool { source != nil || status != .all || !query.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let activeShared = shared.selectedWatchlist {
                SharedWatchlistContentView(list: activeShared, shared: shared, pageWidth: pageWidth, currentPage: currentPage, onOpenURL: onOpenURL)
            } else {
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
        .libraryCanvas()
        .safeAreaInset(edge: .bottom) {
            if let banner = shared.bannerMessage {
                Label(banner, systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.primary)
                    .padding(10).frame(maxWidth: .infinity).background(.bar)
            } else if let error = shared.lastError ?? favorites.lastError {
                Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
                    .padding(10).frame(maxWidth: .infinity).background(.bar)
            }
        }
        .sheet(isPresented: $showingNewList) {
            SharedWatchlistSheet(mode: .create, shared: shared)
        }
        .sheet(isPresented: $showingJoinList) {
            SharedWatchlistSheet(mode: .join, shared: shared)
        }
        .task { await shared.refresh() }
        .background {
            Button("Find in Watchlist") { focusRequest += 1 }.keyboardShortcut("f", modifiers: .command).hidden()
        }
        .navigationTitle(shared.selectedWatchlist?.name ?? "Watchlist")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(shared.selectedWatchlist?.name ?? "Watchlist").font(.largeTitle.weight(.bold)).accessibilityAddTraits(.isHeader)
                if let activeShared = shared.selectedWatchlist {
                    Text("\(activeShared.toWatchCount) to watch · \(activeShared.watchedCount) watched")
                        .font(.callout).foregroundStyle(.secondary)
                } else if !favorites.items.isEmpty {
                    Text("\(favorites.unwatchedCount) to watch · \(favorites.items.count) saved").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if StreamyAccount.shared.user != nil || !shared.watchlists.isEmpty {
                WatchlistSwitcherBar(
                    shared: shared,
                    personalCount: favorites.unwatchedCount,
                    showingNewSheet: $showingNewList,
                    showingJoinSheet: $showingJoinList
                )
            }
            if shared.selectedWatchlist == nil && !favorites.items.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        filters
                        Spacer(minLength: 12)
                        searchField.frame(width: 220)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        ScrollView(.horizontal) { HStack(spacing: 12) { filters } }.scrollIndicators(.never)
                        searchField.frame(maxWidth: .infinity)
                    }
                }
            }
        }
        // Same centered column as Home and Search, so the title stays put when switching pages.
        .padding(.top, Layout.pageTop).padding(.bottom, 14)
        .pageColumn(in: pageWidth)
    }

    private var searchField: some View {
        NativeSearchField(text: $query, prompt: "Search Watchlist", focusRequest: focusRequest)
    }

    @ViewBuilder private var filters: some View {
        Picker("Status", selection: $status) {
            ForEach(WatchlistStatus.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()

        Menu {
            Picker("Source", selection: $sourceID) {
                Text("All Sources").tag("")
                Divider()
                ForEach(favorites.sources) { service in Text(service.displayName).tag(service.rawValue) }
            }
            .pickerStyle(.inline)
        } label: {
            Label(source?.displayName ?? "All Sources", systemImage: "line.3.horizontal.decrease.circle")
        }
        .fixedSize()
        .help("Filter by source")

        Menu {
            Picker("Sort By", selection: $sort) {
                ForEach(WatchlistSort.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort: \(sort.label)", systemImage: "arrow.up.arrow.down")
        }
        .fixedSize()
        .help("Sort the watchlist")
    }

    @ViewBuilder private var content: some View {
        let items = visibleItems
        if favorites.items.isEmpty {
            ContentUnavailableView {
                Label("Your Watchlist Is Empty", systemImage: "bookmark")
            } description: {
                Text("Save films and series you want to watch later. Use the bookmark button on any title, or press ⌘D while viewing a title’s page.")
            } actions: {
                HStack(spacing: 10) {
                    Button("Browse Home", action: onBrowse).buttonStyle(.borderedProminent).fixedSize()
                    Button("Search Titles", action: onSearch).fixedSize()
                }
                .controlSize(.large)
            }
            .frame(maxHeight: .infinity)
        } else if items.isEmpty {
            if !query.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ContentUnavailableView {
                    Label(status == .watched ? "Nothing Marked as Watched" : "No Matching Titles", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("Nothing matches the current filters.")
                } actions: {
                    Button("Show All") { status = .all; sourceID = ""; query = "" }
                }
            }
        } else {
            ScrollView {
                Group {
                    if sort == .source && source == nil {
                        LazyVStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                            ForEach(groups(items), id: \.0) { service, group in
                                VStack(alignment: .leading, spacing: 12) {
                                    HStack(spacing: 8) {
                                        ServiceBadge(service: service, size: 20)
                                        SectionHeader(service.displayName, detail: "\(group.count)")
                                    }
                                    grid(group)
                                }
                            }
                        }
                    } else {
                        grid(items)
                    }
                }
                .padding(.vertical, 22)
                .pageColumn(in: pageWidth)
            }
        }
    }

    private func groups(_ items: [FavoriteItem]) -> [(StreamingService, [FavoriteItem])] {
        var order: [StreamingService] = []
        var grouped: [StreamingService: [FavoriteItem]] = [:]
        for item in items {
            if grouped[item.service] == nil { order.append(item.service) }
            grouped[item.service, default: []].append(item)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    private func grid(_ items: [FavoriteItem]) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
            ForEach(items) { item in WatchlistCard(item: item, entry: history.entry(for: item), favorites: favorites, onOpen: onOpen) }
        }
    }
}

private struct WatchlistCard: View {
    let item: FavoriteItem
    let entry: PlaybackItem?
    let favorites: FavoritesStore
    let onOpen: (FavoriteItem) -> Void
    @State private var hovering = false

    private var subtitle: String {
        if let watchedAt = item.watchedAt { return "\(item.service.displayName) · Watched \(watchedAt.formatted(.relative(presentation: .named)))" }
        if let entry, !entry.completed, entry.hasPlausibleDuration { return "\(item.service.displayName) · \(entry.remainingMinutes)" }
        return "\(item.service.displayName) · Added \(item.dateAdded.formatted(.relative(presentation: .named)))"
    }

    private var resolvedArtwork: URL? {
        if let art = item.artwork, art.scheme == "http" || art.scheme == "https" { return art }
        if let art = entry?.artwork, art.scheme == "http" || art.scheme == "https" { return art }
        return SharedWatchlistStore.youTubeThumbnailURL(for: item.url)
    }

    var body: some View {
        CardButton { onOpen(item) } label: {
            WideCard(title: item.displayTitle, subtitle: subtitle, artwork: resolvedArtwork, service: item.service,
                     progress: item.isWatched ? nil : entry.flatMap { $0.completed || !$0.hasPlausibleDuration ? nil : $0.progress },
                     watched: item.isWatched, showsWatchedBadge: false, width: nil)
        }
        .overlay(alignment: .topTrailing) {
            if item.isWatched || hovering {
                Button { favorites.setWatched(!item.isWatched, id: item.id) } label: {
                    Image(systemName: item.isWatched ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, item.isWatched ? Color.accentColor : Color.black.opacity(0.45))
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                }
                .buttonStyle(.plain)
                .padding(8)
                .help(item.isWatched ? "Mark as To Watch" : "Mark as Watched")
                .accessibilityLabel(item.isWatched ? "Mark \(item.displayTitle) as to watch" : "Mark \(item.displayTitle) as watched")
            }
        }
        .onHover { hovering = $0 }
        .accessibilityAction(named: item.isWatched ? "Mark as To Watch" : "Mark as Watched") { favorites.setWatched(!item.isWatched, id: item.id) }
        .contextMenu {
            Button("Open", systemImage: "arrow.up.right") { onOpen(item) }
            Button(item.isWatched ? "Mark as To Watch" : "Mark as Watched", systemImage: item.isWatched ? "arrow.uturn.backward.circle" : "checkmark.circle") {
                favorites.setWatched(!item.isWatched, id: item.id)
            }
            PlayOnDeviceMenu(title: item.displayTitle, url: item.url)
            if !SharedWatchlistStore.shared.watchlists.isEmpty {
                Menu("Copy to Shared Watchlist", systemImage: "person.2") {
                    ForEach(SharedWatchlistStore.shared.watchlists) { list in
                        Button(list.name) {
                            Task {
                                _ = await SharedWatchlistStore.shared.addItem(
                                    watchlistID: list.id,
                                    title: item.displayTitle,
                                    url: item.url,
                                    service: item.service,
                                    posterURL: item.artwork
                                )
                            }
                        }
                    }
                }
            }
            Button("Copy Link", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.absoluteString, forType: .string)
            }
            Divider()
            Button("Remove from Watchlist", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { favorites.remove(id: item.id) } }
        }
    }
}
