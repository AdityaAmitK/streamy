import SwiftUI

/// Saved titles with search, source and status filters and sorting, like the Mac's `WatchlistView`.
/// Rows with swipe actions on iPhone; a card grid on iPad.
struct WatchlistScreen: View {
    let workspace: MobileWorkspace
    @Binding var tab: AppTab
    @State private var query = ""
    @AppStorage("watchlistSort") private var sort = WatchlistSort.recent
    @AppStorage("watchlistStatus") private var status = WatchlistStatus.all
    @AppStorage("watchlistSource") private var sourceID = ""
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var favorites: FavoritesStore { workspace.favorites }
    private var source: StreamingService? { favorites.sources.first { $0.rawValue == sourceID } }
    private var visibleItems: [FavoriteItem] { favorites.items(matching: query, source: source, status: status, sort: sort) }

    var body: some View {
        NavigationStack {
            content
                .libraryCanvas()
                .navigationTitle("Watchlist")
                .toolbar { if !favorites.items.isEmpty { ToolbarItem(placement: .topBarTrailing) { filterMenu } } }
                .searchable(text: $query, prompt: "Search Watchlist")
                .safeAreaInset(edge: .bottom) {
                    if let error = favorites.lastError {
                        Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
                            .padding(10).frame(maxWidth: .infinity).background(.bar)
                    }
                }
                .refreshable { await workspace.refresh() }
        }
    }

    private var filterMenu: some View {
        Menu {
            Picker("Source", selection: $sourceID) {
                Label("All Sources", systemImage: "square.stack").tag("")
                ForEach(favorites.sources) { service in Text(service.displayName).tag(service.rawValue) }
            }
            .pickerStyle(.menu)
            Picker("Sort By", selection: $sort) {
                ForEach(WatchlistSort.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
        } label: {
            Label("Filter and Sort", systemImage: source == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
    }

    private var statusPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Status", selection: $status) {
                ForEach(WatchlistStatus.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(summary).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var summary: String {
        var parts = ["\(favorites.unwatchedCount) to watch", "\(favorites.items.count) saved"]
        if let source { parts.append(source.displayName) }
        parts.append("Sorted by \(sort.label.lowercased())")
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var content: some View {
        let items = visibleItems
        if favorites.items.isEmpty {
            ContentUnavailableView {
                Label("Your Watchlist Is Empty", systemImage: "bookmark")
            } description: {
                Text("Save films and series to watch later. Anything you save on your Mac appears here too.")
            } actions: {
                Button("Browse Home") { tab = .home }.buttonStyle(.borderedProminent)
                Button("Search Titles") { tab = .search }
            }
        } else if sizeClass == .regular {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    statusPicker.frame(maxWidth: 420, alignment: .leading)
                    if items.isEmpty { emptyFilter.frame(minHeight: 300) } else { grid(items) }
                }
                .padding(.vertical, 12)
                .pageColumn()
            }
        } else {
            List {
                Section { statusPicker }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: Layout.pageInset, bottom: 4, trailing: Layout.pageInset))
                if items.isEmpty {
                    emptyFilter.listRowBackground(Color.clear)
                } else if sort == .source && source == nil {
                    ForEach(groups(items), id: \.0) { service, group in
                        Section {
                            ForEach(group) { row($0) }
                        } header: {
                            HStack(spacing: 8) { ServiceBadge(service: service, size: 18); Text(service.displayName); Text("\(group.count)").foregroundStyle(.secondary) }
                        }
                    }
                } else {
                    Section { ForEach(items) { row($0) } }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private var emptyFilter: some View {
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

    private func subtitle(_ item: FavoriteItem, _ entry: PlaybackItem?) -> String {
        if let watchedAt = item.watchedAt { return "Watched \(watchedAt.formatted(.relative(presentation: .named)))" }
        if let entry, !entry.completed, entry.hasPlausibleDuration { return entry.remainingMinutes }
        return "Added \(item.dateAdded.formatted(.relative(presentation: .named)))"
    }

    private func progress(_ item: FavoriteItem, _ entry: PlaybackItem?) -> Double? {
        item.isWatched ? nil : entry.flatMap { $0.completed || !$0.hasPlausibleDuration ? nil : $0.progress }
    }

    // MARK: iPhone rows

    private func row(_ item: FavoriteItem) -> some View {
        let entry = workspace.history.entry(for: item)
        return Button { NativePlayback.open(item.url) } label: {
            HStack(spacing: 14) {
                Color.clear.frame(width: 112, height: 63)
                    .overlay { ContentArtwork(url: item.artwork ?? entry?.artwork, service: item.service) }
                    .overlay { if item.isWatched { Color.black.opacity(0.35) } }
                    .clipShape(.rect(cornerRadius: 8, style: .continuous))
                    .overlay(alignment: .bottom) {
                        if let value = progress(item, entry) { ProgressLine(value: value).padding(.horizontal, 6).padding(.bottom, 5).accessibilityHidden(true) }
                    }
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(2)
                        .foregroundStyle(item.isWatched ? .secondary : .primary)
                    HStack(spacing: 5) {
                        ServiceBadge(service: item.service, size: 14)
                        Text("\(item.service.displayName) · \(subtitle(item, entry))").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if item.isWatched {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .accessibilityElement(children: .combine)
        .accessibilityValue(item.isWatched ? "Watched" : "")
        .accessibilityHint("Opens in \(item.service.displayName)")
        .swipeActions(edge: .trailing) {
            Button("Remove", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { favorites.remove(id: item.id) } }
        }
        .swipeActions(edge: .leading) {
            Button(item.isWatched ? "To Watch" : "Watched", systemImage: item.isWatched ? "arrow.uturn.backward.circle" : "checkmark.circle") {
                withAnimation(.snappy) { favorites.setWatched(!item.isWatched, id: item.id) }
            }
            .tint(item.isWatched ? .gray : .green)
        }
        .contextMenu { menu(item) }
        .accessibilityAction(named: item.isWatched ? "Mark as To Watch" : "Mark as Watched") { favorites.setWatched(!item.isWatched, id: item.id) }
        .accessibilityAction(named: "Remove from Watchlist") { favorites.remove(id: item.id) }
    }

    @ViewBuilder private func menu(_ item: FavoriteItem) -> some View {
        Button("Play in \(item.service.displayName)", systemImage: "play.fill") { NativePlayback.open(item.url) }
        Button(item.isWatched ? "Mark as To Watch" : "Mark as Watched", systemImage: item.isWatched ? "arrow.uturn.backward.circle" : "checkmark.circle") {
            withAnimation(.snappy) { favorites.setWatched(!item.isWatched, id: item.id) }
        }
        PlayOnDeviceMenu(title: item.displayTitle, url: item.url)
        ShareLink(item: item.url)
        Divider()
        Button("Remove from Watchlist", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { favorites.remove(id: item.id) } }
    }

    // MARK: iPad grid

    private func grid(_ items: [FavoriteItem]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 18, alignment: .top)], alignment: .leading, spacing: 24) {
            ForEach(items) { item in
                let entry = workspace.history.entry(for: item)
                Button { NativePlayback.open(item.url) } label: {
                    WideCard(title: item.displayTitle, subtitle: "\(item.service.displayName) · \(subtitle(item, entry))",
                             artwork: item.artwork ?? entry?.artwork, service: item.service,
                             progress: progress(item, entry), watched: item.isWatched, width: nil)
                }
                .buttonStyle(PressableButtonStyle())
                .contextMenu { menu(item) }
                .accessibilityAction(named: item.isWatched ? "Mark as To Watch" : "Mark as Watched") { favorites.setWatched(!item.isWatched, id: item.id) }
            }
        }
    }
}
