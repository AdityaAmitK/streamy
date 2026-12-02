import SwiftUI
import UIKit

/// Home: new videos from YouTube subscriptions, the watchlist's next titles, then discovery on the user's services.
/// Same sections and settings as the Mac's `LibraryHome`.
struct HomeScreen: View {
    let workspace: MobileWorkspace
    @Binding var tab: AppTab
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visible = ServiceSelection.defaultVisible
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("discoveryFilter") private var discoveryFilter = ""
    @AppStorage("catalogLanguages") private var languageSelection = "en,hi,mr"
    @AppStorage("homeShowsSubscriptions") private var showsSubscriptions = true
    @AppStorage(LiveSportsStore.enabledKey) private var showsLiveSports = true
    @AppStorage(LiveSportsStore.favoriteTeamsKey) private var favoriteTeamsRaw = ""
    @State private var notice: CatalogNotice?

    private var catalog: CatalogStore { workspace.catalog }
    private var favorites: FavoritesStore { workspace.favorites }
    private var feed: YouTubeSubscriptions { workspace.subscriptions }
    private var services: [StreamingService] { ServiceSelection.services(order: serviceOrder, visible: visible) }
    private var showsYouTubeFeed: Bool { showsSubscriptions && services.contains(.youtube) }
    private var upNext: [FavoriteItem] { Array(favorites.items.filter { !$0.isWatched }.prefix(12)) }
    private var filterService: StreamingService? { services.first { $0.rawValue == discoveryFilter } }
    private var languages: [String] { CatalogLanguage.selected(languageSelection).map(\.rawValue) }
    private var discoveryTask: String {
        "\(country)|\(catalog.available)|\(services.map(\.rawValue).joined(separator: ","))|\(filterService?.rawValue ?? "")|\(languageSelection)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                    LiveSportsTray(sports: LiveSportsStore.shared) { url, _ in NativePlayback.open(url) }
                    if showsYouTubeFeed { subscriptions }
                    if !upNext.isEmpty { watchlist }
                    if catalog.available { discovery }
                    else if workspace.history.items.isEmpty && favorites.items.isEmpty { gettingStarted }
                    else { discoveryHint }
                    if !catalog.upcoming.isEmpty { upcoming }
                    if !catalog.followed.isEmpty { following }
                }
                .padding(.top, 8).padding(.bottom, 32)
                .pageColumn()
            }
            .libraryCanvas()
            .navigationTitle("Home")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { WatchPartyStore.shared.isPresented = true } label: {
                        Label("Watch Party", systemImage: WatchPartyStore.shared.isInParty ? "person.2.wave.2.fill" : "person.2.wave.2")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { tab = .history } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                }
            }
            .refreshable {
                await workspace.refresh()
                async let feedRefresh: Void = showsYouTubeFeed ? feed.refresh(force: true) : ()
                async let sportsRefresh: Void = (showsLiveSports && !favoriteTeamsRaw.isEmpty) ? LiveSportsStore.shared.refresh(force: true) : ()
                await catalog.discover(country: country, sources: services, filter: filterService, languages: languages, force: true)
                await catalog.refreshUpcoming()
                await feedRefresh
                await sportsRefresh
            }
            .libraryDestinations(workspace)
        }
        .catalogNotice($notice)
        .task(id: discoveryTask) { await catalog.discover(country: country, sources: services, filter: filterService, languages: languages) }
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
                await feed.refresh()
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    private func titleMenu(_ title: CatalogTitle) -> CatalogTitleMenu {
        CatalogTitleMenu(title: title, catalog: catalog, favorites: favorites, country: country, services: services) { notice = $0 }
    }

    // MARK: YouTube

    /// Only shown once the user has signed in to YouTube on this device (Settings → YouTube).
    @ViewBuilder private var subscriptions: some View {
        if !feed.videos.isEmpty {
            let played = Dictionary(workspace.history.items.filter { $0.service == .youtube }.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "New from Subscriptions") {
                    if feed.isRefreshing { ProgressView().controlSize(.small).accessibilityLabel("Updating") }
                }
                Shelf {
                    ForEach(feed.videos) { video in
                        let entry = played[video.url]
                        Button { NativePlayback.open(video.url) } label: {
                            WideCard(title: video.title, subtitle: [video.channel, video.age].filter { !$0.isEmpty }.joined(separator: " · "),
                                     artwork: video.artwork, service: .youtube,
                                     progress: entry.flatMap { $0.isInProgress ? $0.progress : nil },
                                     watched: entry.map { !$0.isInProgress && $0.position > 5 } ?? false,
                                     badge: video.isLive ? "LIVE" : video.duration, badgeIsLive: video.isLive)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .contextMenu {
                            Button("Play in YouTube", systemImage: "play.fill") { NativePlayback.open(video.url) }
                            Button("Save to Watchlist", systemImage: "bookmark") {
                                favorites.add(title: video.title, service: .youtube, url: video.url, artwork: video.artwork)
                                notice = CatalogNotice(text: "Saved to Watchlist")
                            }
                            .disabled(favorites.contains(url: video.url))
                            PlayOnDeviceMenu(title: video.title, url: video.url)
                            ShareLink(item: video.url)
                            Divider()
                            Button("Refresh Subscriptions", systemImage: "arrow.clockwise") { Task { await feed.refresh(force: true) } }
                        }
                    }
                }
            }
        } else if case .failed(let message) = feed.status {
            NoticePanel {
                HStack(spacing: 12) {
                    ServiceBadge(service: .youtube, size: 28)
                    Text(message).font(.subheadline).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Try Again") { Task { await feed.refresh(force: true) } }
                }
            }
        } else if feed.status == .loading {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader("New from Subscriptions")
                ShelfPlaceholders(count: 3, wide: true)
            }
        }
    }

    // MARK: Watchlist

    private var watchlist: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Up Next", detail: favorites.unwatchedCount > upNext.count ? "\(favorites.unwatchedCount) to watch" : nil) {
                HeaderAction(title: "See All") { tab = .watchlist }
            }
            Shelf {
                ForEach(upNext) { item in
                    let entry = workspace.history.entry(for: item)
                    Button { NativePlayback.open(item.url) } label: {
                        WideCard(title: item.displayTitle, subtitle: item.service.displayName, artwork: item.artwork ?? entry?.artwork,
                                 service: item.service, progress: entry.flatMap { $0.completed || !$0.hasPlausibleDuration ? nil : $0.progress })
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityHint("Opens in \(item.service.displayName)")
                    .contextMenu {
                        Button("Play in \(item.service.displayName)", systemImage: "play.fill") { NativePlayback.open(item.url) }
                        Button("Mark as Watched", systemImage: "checkmark.circle") { withAnimation(.snappy) { favorites.setWatched(true, id: item.id) } }
                        PlayOnDeviceMenu(title: item.displayTitle, url: item.url)
                        ShareLink(item: item.url)
                        Divider()
                        Button("Remove from Watchlist", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { favorites.remove(id: item.id) } }
                    }
                }
            }
        }
    }

    // MARK: Discovery

    @ViewBuilder private var discovery: some View {
        let scope = catalog.discoveryScope
        let hasResults = !catalog.discoveryFilms.isEmpty || !catalog.discoverySeries.isEmpty
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: scope?.personalized == false ? "Popular Now" : "Popular on Your Services") {
                    if catalog.discoveryLoading { ProgressView().controlSize(.small).accessibilityLabel("Loading") }
                }
                filters(scope)
            }
            if !hasResults, let error = catalog.discoveryError {
                NoticePanel {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
                        Button("Try Again") { retry() }
                    }
                }
            } else if !hasResults && catalog.discoveryLoading {
                ShelfPlaceholders()
            } else if !hasResults {
                Text("Nothing is reported for this selection right now.").font(.subheadline).foregroundStyle(.secondary)
            } else {
                rankedShelf("Top 10 Films", catalog.discoveryFilms)
                rankedShelf("Top 10 Series", catalog.discoverySeries)
                if !catalog.discoveryGenres.isEmpty {
                    SectionHeader("Browse by Genre").padding(.top, 8)
                    ForEach(catalog.discoveryGenres) { genre in posterShelf(genre.name, genre.titles, showsKind: true) }
                }
            }
            if hasResults, let error = catalog.discoveryError {
                retryNote("Couldn’t update: \(error)")
            } else if let note = discoveryNote(scope) {
                if scope?.retryable == true { retryNote(note) } else { Text(note).font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }

    private func filters(_ scope: DiscoveryScope?) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                CatalogLanguageMenu(selection: $languageSelection)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.quaternary.opacity(0.45), in: Capsule())
                if let scope, scope.matched.count > 1 {
                    Divider().frame(height: 20)
                    FilterChip(title: "All", selected: scope.filter == nil) { discoveryFilter = "" }
                    ForEach(scope.matched) { service in
                        FilterChip(title: service.displayName, service: service, selected: scope.filter == service) { discoveryFilter = service.rawValue }
                    }
                }
            }
        }
        .scrollIndicators(.never)
        .contentMargins(.horizontal, Layout.pageInset, for: .scrollContent)
        .padding(.horizontal, -Layout.pageInset)
    }

    private func retry() {
        Task { await catalog.discover(country: country, sources: services, filter: filterService, languages: languages, force: true) }
    }

    private func retryNote(_ text: String) -> some View {
        HStack(spacing: 8) {
            Text(text).font(.footnote).foregroundStyle(.secondary)
            Button("Try Again", action: retry).font(.footnote.weight(.medium)).disabled(catalog.discoveryLoading)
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
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if titles.count > 6 {
                        NavigationLink(value: ShelfRoute(name: title, titles: titles)) { Text("See All").font(.subheadline.weight(.medium)) }
                    }
                }
                Shelf(spacing: 12) {
                    ForEach(titles, id: \.key) { title in
                        NavigationLink(value: title) { CatalogPoster(title: title, showsKind: showsKind) }
                            .buttonStyle(PressableButtonStyle())
                            .contextMenu { titleMenu(title) }
                    }
                }
            }
        }
    }

    private static let numeralSize: CGFloat = 104
    private static let numeralDescent = abs(UIFont.systemFont(ofSize: numeralSize, weight: .heavy).descender)

    /// The ten most popular titles with large rank numerals, giving the first shelves a distinct rhythm.
    @ViewBuilder private func rankedShelf(_ title: String, _ titles: [CatalogTitle]) -> some View {
        if !titles.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if titles.count > 10 {
                        NavigationLink(value: ShelfRoute(name: title.replacingOccurrences(of: "Top 10 ", with: "Popular "), titles: titles)) {
                            Text("Browse All").font(.subheadline.weight(.medium))
                        }
                    }
                }
                Shelf(spacing: 8) {
                    ForEach(Array(titles.prefix(10).enumerated()), id: \.element.key) { index, title in
                        NavigationLink(value: title) {
                            HStack(alignment: .bottom, spacing: -12) {
                                numeral(index + 1)
                                CatalogPoster(title: title)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Number \(index + 1), \(title.displayTitle), \(title.year)")
                        }
                        .buttonStyle(PressableButtonStyle())
                        .contextMenu { titleMenu(title) }
                    }
                }
            }
        }
    }

    private func numeral(_ rank: Int) -> some View {
        let font = Font.system(size: Self.numeralSize, weight: .heavy, design: .rounded)
        return Text("\(rank)")
            .font(font)
            .foregroundStyle(LinearGradient(colors: [.primary.opacity(0.34), .primary.opacity(0.06)], startPoint: .top, endPoint: .bottom))
            // A hairline rim lifts the numeral off the canvas, like embossed signage.
            .overlay {
                LinearGradient(colors: [.white.opacity(0.3), .clear], startPoint: .top, endPoint: .center)
                    .mask { Text("\(rank)").font(font) }
                    .offset(y: -1.5)
            }
            .frame(minWidth: 48)
            // Seats the digits on the poster's bottom edge without the empty descender.
            .padding(.bottom, -Self.numeralDescent)
            .accessibilityHidden(true)
    }

    // MARK: Setup

    private var gettingStarted: some View {
        NoticePanel {
            VStack(alignment: .leading, spacing: 10) {
                Label("Your library syncs from your Mac", systemImage: "icloud").font(.headline)
                Text("Titles you save on any device appear here. Add a catalog token in Settings to browse what’s popular on your services.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Open Settings") { tab = .settings }.buttonStyle(.bordered)
            }
        }
    }

    private var discoveryHint: some View {
        NoticePanel {
            HStack(spacing: 12) {
                Image(systemName: "sparkle.magnifyingglass").font(.title3).foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Discover films and series").font(.subheadline.weight(.semibold))
                    Text("Add a catalog token in Settings, or let it sync from your Mac.").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Settings") { tab = .settings }.buttonStyle(.bordered).controlSize(.small)
            }
        }
    }

    // MARK: Series

    private var upcoming: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("Coming Up", detail: "Announced air dates")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], alignment: .leading, spacing: 10) {
                ForEach(catalog.upcoming.prefix(6)) { episode in
                    NavigationLink(value: episode.series) {
                        HStack(spacing: 12) {
                            ContentArtwork(url: episode.series.artwork, service: nil).frame(width: 40, height: 60).clipShape(.rect(cornerRadius: 6, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(episode.series.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text("S\(episode.season), E\(episode.episode) · \(episode.name)").font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 8)
                            Text(episode.airDate.airDateLabel).font(.subheadline.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(10)
                        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle(scale: 0.98))
                    .foregroundStyle(.primary)
                    .accessibilityElement(children: .combine)
                }
            }
            Text("Regional streaming availability may differ from the air date.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var following: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("Series You Follow")
            Shelf(spacing: 12) {
                ForEach(catalog.followed) { title in
                    NavigationLink(value: title) { CatalogPoster(title: title) }
                        .buttonStyle(PressableButtonStyle())
                        .contextMenu { titleMenu(title) }
                }
            }
            if let error = catalog.upcomingError { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}
