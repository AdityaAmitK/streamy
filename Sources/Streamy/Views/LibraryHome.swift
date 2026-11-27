import SwiftUI

struct LibraryHome: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore
    /// Hidden when the docked sidebar already lists every source.
    var showsSourceShortcuts = true
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visible = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("discoveryFilter") private var discoveryFilter = ""
    @AppStorage("catalogLanguages") private var languageSelection = "en,hi,mr"
    @State private var selectedTitle: CatalogTitle?
    @AppStorage("homeTipsDismissed") private var tipsDismissed = false
    @AppStorage("homeShowsSubscriptions") private var showsSubscriptions = true
    @AppStorage(LiveSportsStore.enabledKey) private var showsLiveSports = true
    @AppStorage(LiveSportsStore.favoriteTeamsKey) private var favoriteTeamsRaw = ""
    @State private var expandedShelf: GenreShelf?
    @State private var notice: CatalogNotice?
    @State private var pageWidth: CGFloat = 0

    private var services: [StreamingService] {
        StreamingService.ordered(serviceOrder).filter { store.services.contains($0) && visible.split(separator: ",").contains(Substring($0.rawValue)) }
    }
    private var showsYouTubeFeed: Bool { showsSubscriptions && services.contains(.youtube) }
    private var upNext: [FavoriteItem] { favorites.items.filter { !$0.isWatched }.prefix(12).map { $0 } }
    private var filterService: StreamingService? { services.first { $0.rawValue == discoveryFilter } }
    private var discoveryTask: String {
        "\(country)|\(catalog.available)|\(services.map(\.rawValue).joined(separator: ","))|\(filterService?.rawValue ?? "")|\(languageSelection)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                header.reveal(0)
                if !tipsDismissed { tips.transition(.opacity.combined(with: .move(edge: .top))) }
                LiveSportsTray(sports: LiveSportsStore.shared) { url, service in store.open(url, in: service) }.reveal(1)
                if showsYouTubeFeed { SubscriptionsShelf(store: store, favorites: favorites).reveal(1) }
                if showsSourceShortcuts { sources.reveal(2) }
                if !upNext.isEmpty { watchlist.reveal(4) }
                if catalog.available { discovery.reveal(5) }
                else if store.history.items.isEmpty && favorites.items.isEmpty { gettingStarted.reveal(5) }
                if !catalog.upcoming.isEmpty { upcoming.reveal(6) }
                if !catalog.followed.isEmpty { following.reveal(6) }
                if let error = store.history.error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.top, Layout.pageTop).padding(.bottom, 36)
            .pageColumn(in: pageWidth)
        }
        // Measured outside the scroller, like Search and History, so page titles line up when switching pages.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
        .libraryCanvas()
        .catalogNotice($notice)
        .task(id: discoveryTask) { await catalog.discover(country: country, sources: services, filter: filterService, languages: CatalogLanguage.selected(languageSelection).map(\.rawValue)) }
        .task(id: "\(catalog.available):\(catalog.followed.map(\.key).joined(separator: ","))") { await catalog.refreshUpcoming() }
        .task(id: "\(showsLiveSports):\(favoriteTeamsRaw)") {
            guard showsLiveSports && !favoriteTeamsRaw.isEmpty else { return }
            while !Task.isCancelled {
                await LiveSportsStore.shared.refresh()
                let interval = LiveSportsStore.shared.liveMatches.isEmpty ? 300 : 60
                try? await Task.sleep(for: .seconds(interval))
            }
        }
        .task(id: showsYouTubeFeed) {
            // Cached videos show at once; the list refreshes in the background, then every ten minutes while Home is open.
            guard showsYouTubeFeed else { return }
            while !Task.isCancelled {
                await store.subscriptions.refresh()
                try? await Task.sleep(for: .seconds(600))
            }
        }
        .task {
            // After Home settles, warm the most-used sources so the first switch feels instant.
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { store.prewarm(services) }
        }
        .sheet(item: $selectedTitle) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
        .sheet(item: $expandedShelf) { shelf in
            ShelfGrid(shelf: shelf, catalog: catalog, store: store, favorites: favorites)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Text("Home").font(.largeTitle.weight(.bold)).accessibilityAddTraits(.isHeader)
            Spacer()
            Button { store.showHistory() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text("History")
                    let count = store.history.continuing.count
                    if count > 0 {
                        Text("\(count)").font(.caption.weight(.semibold)).monospacedDigit()
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                            .accessibilityLabel("\(count) in progress")
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12).frame(height: 34)
                .background(.quaternary.opacity(0.5), in: Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(0.06)))
                .hoverHighlight()
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Resume titles and see everything you played (⌘Y)")
            Button { store.showSearch() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    Text("Films, series, and your library")
                    Spacer(minLength: 24)
                    Text("⌘K").font(.callout.monospaced()).foregroundStyle(.secondary)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12).frame(width: 320, height: 34)
                .background(.quaternary.opacity(0.5), in: Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(0.06)))
                .hoverHighlight()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
        }
    }

    /// First-run guide to the shortcuts that matter most; dismissed for good with one click.
    private var tips: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "keyboard").font(.title2).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Get Around Faster").font(.headline)
                // Narrow windows get a single compact line, so the tips never push browsing down.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { tipItems }
                    HStack(spacing: 16) { tip("⌘K", "Search"); tip("⇧⌘F", "Viewing mode"); tip("⌘/", "All shortcuts") }
                    HStack(spacing: 16) { tip("⌘K", "Search"); tip("⌘/", "Shortcuts") }
                }
            }
            Spacer(minLength: 8)
            Button("All Shortcuts") { store.showsShortcuts = true }
            Button { withAnimation(.snappy) { tipsDismissed = true } } label: { Image(systemName: "xmark").font(.callout.weight(.semibold)) }
                .buttonStyle(.borderless).help("Hide tips").accessibilityLabel("Hide tips")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.accentColor.opacity(0.18)))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var tipItems: some View {
        tip("⌘K", "Search everything")
        tip("⌘1–⌘7", "Switch source")
        tip("⇧⌘F", "Viewing mode")
        tip("⌘S", "Sidebar")
        tip("Right-click", "Video options")
    }

    private func tip(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 6) {
            Text(keys).font(.callout.monospaced().weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var sources: some View {
        Shelf(spacing: 8) {
            ForEach(services) { service in
                Button { store.select(service) } label: { SourceChip(service: service) }
                    .buttonStyle(PressableButtonStyle(scale: 0.96))
                    .help("Open \(service.displayName)")
            }
            Button { store.showsSources = true } label: {
                Image(systemName: "plus").font(.callout.weight(.medium)).frame(width: 32, height: 32)
                    .background(.quaternary.opacity(0.45), in: Circle()).contentShape(Circle())
            }
            .buttonStyle(.plain).help("Manage Sources").accessibilityLabel("Manage sources")
        }
    }

    private var watchlist: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Watchlist", detail: favorites.unwatchedCount > upNext.count ? "\(favorites.unwatchedCount) to watch" : nil) {
                HeaderAction(title: "See All") { store.showWatchlist() }
            }
            Shelf {
                ForEach(upNext) { item in
                    let entry = store.history.entry(for: item)
                    CardButton { store.open(item.url, in: item.service) } label: {
                        WideCard(title: item.displayTitle, subtitle: item.service.displayName, artwork: item.artwork ?? entry?.artwork,
                                 service: item.service, progress: entry.flatMap { $0.completed || !$0.hasPlausibleDuration ? nil : $0.progress })
                    }
                    .contextMenu {
                        Button("Mark as Watched", systemImage: "checkmark.circle") { withAnimation(.snappy) { favorites.setWatched(true, id: item.id) } }
                        PlayOnDeviceMenu(title: item.displayTitle, url: item.url)
                        Divider()
                        Button("Remove from Watchlist", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { favorites.remove(id: item.id) } }
                    }
                }
            }
        }
    }

    @ViewBuilder private var discovery: some View {
        let scope = catalog.discoveryScope
        let personalized = scope?.personalized ?? true
        let hasResults = !catalog.discoveryFilms.isEmpty || !catalog.discoverySeries.isEmpty
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: personalized ? "Popular on Your Services" : "Popular Now") {
                if catalog.discoveryLoading { ProgressView().controlSize(.small).accessibilityLabel("Loading") }
                HeaderAction(title: "Search All Titles") { store.showSearch() }
            }
            HStack(spacing: 12) {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).accessibilityHidden(true)
                if let scope, scope.matched.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            FilterChip(title: "All", selected: scope.filter == nil) { discoveryFilter = "" }
                            ForEach(scope.matched) { service in
                                FilterChip(title: service.displayName, service: service, selected: scope.filter == service) { discoveryFilter = service.rawValue }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
                Spacer(minLength: 0)
                CatalogLanguageFilter(selection: $languageSelection)
            }
            if !hasResults, let error = catalog.discoveryError {
                HStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    Button("Try Again") { Task { await catalog.discover(country: country, sources: services, filter: filterService, languages: CatalogLanguage.selected(languageSelection).map(\.rawValue), force: true) } }
                }
                .font(.callout)
            } else if !hasResults && catalog.discoveryLoading {
                PosterPlaceholders()
            } else if !hasResults {
                Text("Nothing is reported for this selection right now.").font(.callout).foregroundStyle(.secondary)
            } else {
                rankedShelf("Top 10 Films", catalog.discoveryFilms)
                rankedShelf("Top 10 Series", catalog.discoverySeries)
                if !catalog.discoveryGenres.isEmpty {
                    SectionHeader("Browse by Genre")
                        .padding(.top, 12)
                    ForEach(catalog.discoveryGenres) { genre in
                        posterShelf(genre.name, genre.titles, showsKind: true)
                    }
                }
            }
            if hasResults, let error = catalog.discoveryError {
                retryNote("Couldn’t update: \(error)")
            } else if let note = discoveryNote(scope) {
                if scope?.retryable == true { retryNote(note) }
                else { Text(note).font(.subheadline).foregroundStyle(.secondary) }
            }
        }
    }

    private func retryNote(_ text: String) -> some View {
        HStack(spacing: 8) {
            Text(text).font(.subheadline).foregroundStyle(.secondary)
            Button("Try Again") { Task { await catalog.discover(country: country, sources: services, filter: filterService, languages: CatalogLanguage.selected(languageSelection).map(\.rawValue), force: true) } }
                .buttonStyle(.borderless).font(.subheadline)
                .disabled(catalog.discoveryLoading)
        }
    }

    private func discoveryNote(_ scope: DiscoveryScope?) -> String? {
        guard let scope else { return nil }
        if let reason = scope.fallbackReason { return reason }
        guard !scope.unmatched.isEmpty else { return nil }
        let region = Locale.current.localizedString(forRegionCode: country) ?? country
        let names = scope.unmatched.map(\.displayName).formatted(.list(type: .and))
        return "\(names) \(scope.unmatched.count == 1 ? "isn’t" : "aren’t") in the catalog’s provider list for \(region)."
    }

    @ViewBuilder private func posterShelf(_ title: String, _ titles: [CatalogTitle], showsKind: Bool = false) -> some View {
        if !titles.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if titles.count > 6 {
                        HeaderAction(title: "See All \(titles.count)") { expandedShelf = GenreShelf(name: title, titles: titles) }
                    }
                }
                Shelf {
                    ForEach(titles, id: \.key) { title in
                        CardButton(action: { selectedTitle = title }, onDwell: { catalog.prefetch(title, country: country) })  { CatalogPoster(title: title, showsKind: showsKind) }
                            .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) { selectedTitle = title }
                    }
                }
            }
        }
    }

    private static let numeralDescent = abs(NSFont.systemFont(ofSize: 120, weight: .heavy).descender)

    /// The ten most popular titles with large rank numerals, giving the first shelves a distinct rhythm.
    @ViewBuilder private func rankedShelf(_ title: String, _ titles: [CatalogTitle]) -> some View {
        if !titles.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if titles.count > 10 {
                        HeaderAction(title: "Browse All \(titles.count)") {
                            expandedShelf = GenreShelf(name: title.replacingOccurrences(of: "Top 10 ", with: "Popular "), titles: titles)
                        }
                    }
                }
                Shelf(spacing: 10) {
                    ForEach(Array(titles.prefix(10).enumerated()), id: \.element.key) { index, title in
                        CardButton(action: { selectedTitle = title }, onDwell: { catalog.prefetch(title, country: country) }) {
                            HStack(alignment: .bottom, spacing: -14) {
                                Text("\(index + 1)")
                                    .font(.system(size: 120, weight: .heavy, design: .rounded))
                                    .foregroundStyle(LinearGradient(colors: [.primary.opacity(0.34), .primary.opacity(0.06)], startPoint: .top, endPoint: .bottom))
                                    // A hairline rim lifts the numeral off the canvas, like embossed signage.
                                    .overlay {
                                        LinearGradient(colors: [.white.opacity(0.3), .clear], startPoint: .top, endPoint: .center)
                                            .mask { Text("\(index + 1)").font(.system(size: 120, weight: .heavy, design: .rounded)) }
                                            .offset(y: -1.5)
                                    }
                                    .frame(minWidth: 56)
                                    // Digits sit on the baseline; dropping the empty descender from layout seats them on the
                                    // poster's bottom edge while keeping the shelf's measured height.
                                    .padding(.bottom, -Self.numeralDescent)
                                    .accessibilityHidden(true)
                                CatalogPoster(title: title)
                            }
                            .accessibilityLabel("Number \(index + 1), \(title.displayTitle), \(title.year)")
                        }
                        .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) { selectedTitle = title }
                    }
                }
            }
        }
    }

    private var gettingStarted: some View {
        HStack(spacing: 14) {
            Image(systemName: "play.rectangle.on.rectangle").font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text("Choose a source to start watching").font(.headline)
                Text("Titles you play appear in History to resume. Turn on discovery to browse films and series on your services.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            SettingsLink { Text("Turn On Discovery…") }
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var upcoming: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Coming Up", detail: "Announced air dates") { EmptyView() }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], alignment: .leading, spacing: 10) {
                ForEach(catalog.upcoming.prefix(6)) { episode in
                    Button { selectedTitle = episode.series } label: {
                        HStack(spacing: 12) {
                            ContentArtwork(url: episode.series.artwork, service: nil).frame(width: 36, height: 54).clipShape(.rect(cornerRadius: 4))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(episode.series.displayTitle).font(.callout.weight(.semibold)).lineLimit(1)
                                Text("S\(episode.season), E\(episode.episode) · \(episode.name)").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Text(episode.airDate.airDateLabel).font(.callout.weight(.medium)).monospacedDigit()
                        }
                        .padding(10)
                        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                }
            }
            Text("Regional streaming availability may differ from the air date.").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var following: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("Series You Follow")
            Shelf {
                ForEach(catalog.followed) { title in
                    CardButton(action: { selectedTitle = title }, onDwell: { catalog.prefetch(title, country: country) })  { CatalogPoster(title: title) }
                        .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) {
                            selectedTitle = title
                        } extra: {
                            Button("Unfollow") { catalog.toggleFollow(title) }
                        }
                }
            }
            if let error = catalog.upcomingError { Text(error).font(.subheadline).foregroundStyle(.secondary) }
        }
    }
}

/// Every title in a shelf as a grid, so a long row can be scanned at once.
private struct ShelfGrid: View {
    let shelf: GenreShelf
    let catalog: CatalogStore
    let store: WebViewStore
    let favorites: FavoritesStore
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var selected: CatalogTitle?
    @State private var notice: CatalogNotice?
    @Environment(\.dismiss) private var dismiss
    @State private var size: CGSize = {
        let window = (NSApp.keyWindow ?? NSApp.mainWindow)?.frame.size ?? CGSize(width: 1280, height: 860)
        return CGSize(width: max(560, min(980, window.width - 60)), height: max(460, min(820, window.height - 70)))
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(shelf.name).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("\(shelf.titles.count) titles").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(24)
            Divider()
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.poster.width, maximum: Layout.poster.width + 20), spacing: 18, alignment: .top)],
                          alignment: .leading, spacing: 22) {
                    ForEach(shelf.titles, id: \.key) { title in
                        CardButton(action: { selected = title }, onDwell: { catalog.prefetch(title, country: country) }) {
                            CatalogPoster(title: title, showsKind: true)
                        }
                        .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) { selected = title }
                    }
                }
                .padding(24)
            }
        }
        .catalogNotice($notice)
        .frame(width: size.width, height: size.height)
        .sheet(item: $selected) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
    }
}
