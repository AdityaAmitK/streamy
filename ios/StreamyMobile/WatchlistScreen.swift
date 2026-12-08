import SwiftUI

/// Saved titles with search, source and status filters and sorting, like the Mac's `WatchlistView`.
/// Rows with swipe actions on iPhone; a card grid on iPad.
struct WatchlistScreen: View {
    let workspace: MobileWorkspace
    @Binding var tab: AppTab
    @State private var shared = SharedWatchlistStore.shared
    @State private var query = ""
    @State private var sharedStatus = WatchlistStatus.unwatched
    @State private var showingNewList = false
    @State private var showingJoinList = false
    @State private var showingAddLink = false
    @State private var inputDraft = ""
    @State private var linkDraft = ""
    @State private var linkTitleDraft = ""
    @AppStorage("watchlistSort") private var sort = WatchlistSort.recent
    @AppStorage("watchlistStatus") private var status = WatchlistStatus.all
    @AppStorage("watchlistSource") private var sourceID = ""
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var favorites: FavoritesStore { workspace.favorites }
    private var source: StreamingService? { favorites.sources.first { $0.rawValue == sourceID } }
    private var visibleItems: [FavoriteItem] { favorites.items(matching: query, source: source, status: status, sort: sort) }

    var body: some View {
        NavigationStack {
            Group {
                if let activeShared = shared.selectedWatchlist {
                    sharedContent(activeShared)
                } else {
                    content
                }
            }
            .libraryCanvas()
            .navigationTitle(shared.selectedWatchlist?.name ?? "Watchlist")
            .toolbar {
                if StreamyAccount.shared.user != nil || !shared.watchlists.isEmpty {
                    ToolbarItem(placement: .topBarLeading) { listSwitcherMenu }
                }
                if let activeShared = shared.selectedWatchlist {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { linkDraft = ""; linkTitleDraft = ""; showingAddLink = true } label: {
                            Label("Add Link", systemImage: "plus")
                        }
                        ShareLink(item: shared.inviteURL(for: activeShared.code)) {
                            Label("Share List", systemImage: "square.and.arrow.up")
                        }
                    }
                } else if !favorites.items.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) { filterMenu }
                }
            }
            .searchable(text: $query, prompt: shared.selectedWatchlist == nil ? "Search Watchlist" : "Filter List")
            .safeAreaInset(edge: .bottom) {
                if let banner = shared.bannerMessage {
                    Label(banner, systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(.primary)
                        .padding(10).frame(maxWidth: .infinity).background(.bar)
                } else if let error = shared.lastError ?? favorites.lastError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
                        .padding(10).frame(maxWidth: .infinity).background(.bar)
                }
            }
            .refreshable {
                await workspace.refresh()
                await shared.refresh()
            }
            .task { await shared.refresh() }
            .alert("New Shared Watchlist", isPresented: $showingNewList) {
                TextField("e.g. Me & Bro", text: $inputDraft)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    let name = inputDraft
                    Task { _ = await shared.create(name: name) }
                }
            }
            .alert("Join Shared Watchlist", isPresented: $showingJoinList) {
                TextField("6-character code or link", text: $inputDraft)
                Button("Cancel", role: .cancel) {}
                Button("Join") {
                    let code = inputDraft
                    Task { _ = await shared.joinByCode(code) }
                }
            }
            .alert("Add Link", isPresented: $showingAddLink) {
                TextField("Video URL (YouTube, Netflix, etc.)", text: $linkDraft)
                TextField("Title (optional)", text: $linkTitleDraft)
                Button("Cancel", role: .cancel) {}
                Button("Add") {
                    guard let list = shared.selectedWatchlist else { return }
                    let raw = linkDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let normalized = raw.contains("://") ? raw : "https://\(raw)"
                    guard let url = URL(string: normalized), url.host != nil else { return }
                    let svc = StreamingService.allCases.first { $0.owns(host: url.host ?? "") }
                    let title = linkTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        _ = await shared.addItem(
                            watchlistID: list.id,
                            title: title.isEmpty ? (svc?.displayName ?? url.host ?? "Video") : title,
                            url: url,
                            service: svc
                        )
                    }
                }
            }
        }
    }

    private var listSwitcherMenu: some View {
        Menu {
            Button {
                shared.selectWatchlist(nil)
            } label: {
                Label("Personal (\(favorites.unwatchedCount))", systemImage: shared.selectedWatchlistID == nil ? "checkmark" : "bookmark")
            }
            if !shared.watchlists.isEmpty {
                Divider()
                ForEach(shared.watchlists) { list in
                    Button {
                        shared.selectWatchlist(list.id)
                    } label: {
                        let suffix = list.isLive ? " · Live" : " (\(list.toWatchCount))"
                        Label(list.name + suffix, systemImage: shared.selectedWatchlistID == list.id ? "checkmark" : "person.2")
                    }
                }
            }
            Divider()
            Button("New Shared Watchlist…", systemImage: "plus") { inputDraft = ""; showingNewList = true }
            Button("Join with Code…", systemImage: "person.badge.plus") { inputDraft = ""; showingJoinList = true }
        } label: {
            HStack(spacing: 4) {
                if shared.selectedWatchlist?.isLive == true {
                    Circle().fill(.green).frame(width: 7, height: 7)
                }
                Text(shared.selectedWatchlist == nil ? "Lists" : "Switch")
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline.weight(.medium))
        }
    }

    @ViewBuilder
    private func sharedContent(_ list: SharedWatchlistSummary) -> some View {
        let baseItems: [SharedWatchlistItem] = switch sharedStatus {
        case .unwatched: shared.toWatchItems(for: list.id)
        case .watched: shared.watchedItems(for: list.id)
        case .all: shared.toWatchItems(for: list.id) + shared.watchedItems(for: list.id)
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let items = q.isEmpty ? baseItems : baseItems.filter {
            $0.title.lowercased().contains(q) || $0.addedByName.lowercased().contains(q)
        }

        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    if list.isLive {
                        HStack(spacing: 8) {
                            Circle().fill(.green).frame(width: 8, height: 8)
                            Text("\(list.liveMemberCount) watching live · Code \(list.code)")
                                .font(.footnote.weight(.medium))
                            Spacer()
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                    }
                    Picker("Status", selection: $sharedStatus) {
                        ForEach(WatchlistStatus.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("\(list.toWatchCount) to watch · \(list.watchedCount) watched · \(list.memberCount) member\(list.memberCount == 1 ? "" : "s") · Code \(list.code)")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: Layout.pageInset, bottom: 4, trailing: Layout.pageInset))

            if items.isEmpty {
                ContentUnavailableView {
                    Label(sharedStatus == .watched ? "Nothing Watched Yet" : "No Videos Queued",
                          systemImage: sharedStatus == .watched ? "checkmark.circle" : "list.and.film")
                } description: {
                    Text(sharedStatus == .watched
                         ? "Videos finished together appear here automatically."
                         : "Tap + to add a link, or share code \(list.code) so others can add videos too.")
                }
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(items) { item in
                        sharedRow(item, list: list)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func sharedRow(_ item: SharedWatchlistItem, list: SharedWatchlistSummary) -> some View {
        Button {
            if let url = item.url { NativePlayback.open(url) }
        } label: {
            HStack(spacing: 14) {
                Color.clear.frame(width: 112, height: 63)
                    .overlay { ContentArtwork(url: item.artworkURL, service: item.resolvedService) }
                    .overlay { if item.isWatched { Color.black.opacity(0.35) } }
                    .clipShape(.rect(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        .foregroundStyle(item.isWatched ? .secondary : .primary)
                    HStack(spacing: 5) {
                        ServiceBadge(service: item.resolvedService, size: 14)
                        Text("\(item.resolvedService.displayName) · \(item.addedByName)")
                            .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if item.isWatched {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing) {
            Button("Remove", systemImage: "trash", role: .destructive) {
                Task { await shared.removeItem(watchlistID: list.id, itemID: item.id) }
            }
        }
        .swipeActions(edge: .leading) {
            Button(item.isWatched ? "To Watch" : "Watched",
                   systemImage: item.isWatched ? "arrow.uturn.backward.circle" : "checkmark.circle") {
                Task { await shared.setWatched(!item.isWatched, watchlistID: list.id, itemID: item.id) }
            }
            .tint(item.isWatched ? .gray : .green)
        }
        .contextMenu {
            if let url = item.url {
                Button("Open in \(item.resolvedService.displayName)", systemImage: "play.fill") { NativePlayback.open(url) }
                PlayOnDeviceMenu(title: item.title, url: url)
                ShareLink(item: url)
            }
            if !item.isWatched {
                Button("Move to Top", systemImage: "arrow.up.to.line") {
                    Task { await shared.moveItem(watchlistID: list.id, itemID: item.id) }
                }
            }
            Button(item.isWatched ? "Mark as To Watch" : "Mark as Watched",
                   systemImage: item.isWatched ? "arrow.uturn.backward.circle" : "checkmark.circle") {
                Task { await shared.setWatched(!item.isWatched, watchlistID: list.id, itemID: item.id) }
            }
            Divider()
            Button("Remove from List", systemImage: "trash", role: .destructive) {
                Task { await shared.removeItem(watchlistID: list.id, itemID: item.id) }
            }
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
                Text("Save films and series to watch later. Tap Save on any title to add it here.")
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
        if !shared.watchlists.isEmpty {
            Menu("Copy to Shared Watchlist", systemImage: "person.2") {
                ForEach(shared.watchlists) { list in
                    Button(list.name) {
                        Task {
                            _ = await shared.addItem(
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
