import SwiftUI

struct LibraryHome: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visible = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("discoveryFilter") private var discoveryFilter = ""
    @AppStorage("catalogLanguages") private var languageSelection = "en,hi,mr"
    @State private var selectedTitle: CatalogTitle?

    private var services: [StreamingService] {
        StreamingService.ordered(serviceOrder).filter { store.services.contains($0) && visible.split(separator: ",").contains(Substring($0.rawValue)) }
    }
    private var continuing: [PlaybackItem] { store.history.continuing }
    private var upNext: [FavoriteItem] { favorites.items.filter { !$0.isWatched }.prefix(12).map { $0 } }
    private var filterService: StreamingService? { services.first { $0.rawValue == discoveryFilter } }
    private var discoveryTask: String {
        "\(country)|\(catalog.configured)|\(services.map(\.rawValue).joined(separator: ","))|\(filterService?.rawValue ?? "")|\(languageSelection)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                header
                if let item = continuing.first { ResumeFeature(item: item, store: store) }
                sources
                if continuing.count > 1 { alsoWatching }
                if !upNext.isEmpty { watchlist }
                if catalog.configured { discovery }
                else if continuing.isEmpty && favorites.items.isEmpty { gettingStarted }
                if !catalog.upcoming.isEmpty { upcoming }
                if !catalog.followed.isEmpty { following }
                if let error = store.history.error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: Layout.maxContentWidth, alignment: .leading)
            .padding(.horizontal, Layout.pageInset).padding(.top, 22).padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .background(.windowBackground)
        .task(id: discoveryTask) { await catalog.discover(country: country, sources: services, filter: filterService, languages: CatalogLanguage.selected(languageSelection).map(\.rawValue)) }
        .task(id: "\(catalog.configured):\(catalog.followed.map(\.key).joined(separator: ","))") { await catalog.refreshUpcoming() }
        .sheet(item: $selectedTitle) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Text("Home").font(.largeTitle.weight(.bold)).accessibilityAddTraits(.isHeader)
            Spacer()
            Button { store.showSearch() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    Text("Films, series, and your library")
                    Spacer(minLength: 24)
                    Text("⌘K").font(.caption.monospaced()).foregroundStyle(.tertiary)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10).frame(width: 300, height: 30)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
        }
    }

    private var sources: some View {
        Shelf(spacing: 8) {
            ForEach(services) { service in
                Button { store.select(service) } label: { SourceChip(service: service) }
                    .buttonStyle(.plain)
                    .help("Open \(service.displayName)")
            }
            Button { store.showsSources = true } label: {
                Image(systemName: "plus").font(.callout.weight(.medium)).frame(width: 32, height: 32)
                    .background(.quaternary.opacity(0.45), in: Circle()).contentShape(Circle())
            }
            .buttonStyle(.plain).help("Manage Sources").accessibilityLabel("Manage sources")
        }
    }

    private var alsoWatching: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("Also Watching")
            Shelf {
                ForEach(continuing.dropFirst().prefix(10)) { item in
                    Button { store.resume(item) } label: {
                        WideCard(title: item.displayTitle, subtitle: "\(item.service.displayName) · \(item.remainingMinutes)",
                                 artwork: item.artwork, service: item.service, progress: item.progress)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { Button("Remove from Continue Watching", role: .destructive) { store.history.remove(item) } }
                }
            }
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
                    Button { store.open(item.url, in: item.service) } label: {
                        WideCard(title: item.title, subtitle: item.service.displayName, artwork: item.artwork ?? entry?.artwork,
                                 service: item.service, progress: entry.flatMap { $0.completed ? nil : $0.progress })
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Mark as Watched", systemImage: "checkmark.circle") { favorites.setWatched(true, id: item.id) }
                        Divider()
                        Button("Remove from Watchlist", systemImage: "trash", role: .destructive) { favorites.remove(id: item.id) }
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
            SectionHeader(title: personalized ? "On Your Services" : "Popular Now") {
                if catalog.discoveryLoading { ProgressView().controlSize(.small).accessibilityLabel("Loading") }
                HeaderAction(title: "Search") { store.showSearch() }
            }
            CatalogLanguageFilter(selection: $languageSelection)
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
                posterShelf("Films", catalog.discoveryFilms)
                posterShelf("Series", catalog.discoverySeries)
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
                else { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    private func retryNote(_ text: String) -> some View {
        HStack(spacing: 8) {
            Text(text).font(.caption).foregroundStyle(.secondary)
            Button("Try Again") { Task { await catalog.discover(country: country, sources: services, filter: filterService, languages: CatalogLanguage.selected(languageSelection).map(\.rawValue), force: true) } }
                .buttonStyle(.borderless).font(.caption)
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
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                Shelf {
                    ForEach(titles, id: \.key) { title in
                        Button { selectedTitle = title } label: { CatalogPoster(title: title, showsKind: showsKind) }.buttonStyle(.plain)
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
                Text("Titles you play appear here to resume. Turn on discovery to browse films and series on your services.")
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
                                Text("S\(episode.season), E\(episode.episode) · \(episode.name)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
            Text("Regional streaming availability may differ from the air date.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var following: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("Series You Follow")
            Shelf {
                ForEach(catalog.followed) { title in
                    Button { selectedTitle = title } label: { CatalogPoster(title: title) }
                        .buttonStyle(.plain)
                        .contextMenu { Button("Unfollow") { catalog.toggleFollow(title) } }
                }
            }
            if let error = catalog.upcomingError { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// The most recent unfinished title. Compact enough that Home content stays above the fold.
private struct ResumeFeature: View {
    let item: PlaybackItem
    let store: WebViewStore
    @State private var wide = true
    var body: some View {
        Group {
            if wide {
                HStack(alignment: .center, spacing: 22) {
                    artwork.frame(width: 360, height: 202).clipShape(.rect(cornerRadius: 9, style: .continuous))
                    information.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    artwork.aspectRatio(16 / 9, contentMode: .fit).frame(maxWidth: .infinity)
                        .clipShape(.rect(cornerRadius: 9, style: .continuous))
                    information
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.06)) }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 640 } action: { wide = $0 }
    }

    private var artwork: some View {
        Button { store.resume(item) } label: {
            ContentArtwork(url: item.artwork, service: item.service)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(.rect(cornerRadius: 9, style: .continuous))
                .overlay {
                    Image(systemName: "play.fill").font(.title2).foregroundStyle(.white)
                        .frame(width: 52, height: 52).background(.black.opacity(0.45), in: Circle())
                }
                .contentShape(Rectangle())
                .hoverHighlight()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Resume \(item.displayTitle)")
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Continue Watching").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("Remove from Continue Watching", role: .destructive) { store.history.remove(item) }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Title options")
            }
            Text(item.displayTitle).font(.title2.weight(.semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                ServiceBadge(service: item.service, size: 16)
                Text("\(item.service.displayName) · \(item.remainingMinutes)").font(.callout).foregroundStyle(.secondary)
            }
            ProgressLine(value: item.progress).frame(maxWidth: 320)
            Button { store.resume(item) } label: { Label("Resume", systemImage: "play.fill").padding(.horizontal, 6) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .padding(.top, 4)
        }
    }
}

extension PlaybackItem {
    var displayTitle: String {
        var value = title
        if value.lowercased().hasPrefix("watch ") { value = String(value.dropFirst(6)) }
        for suffix in [" on \(service.displayName)", " - \(service.displayName)", " | \(service.displayName)"] {
            if value.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]) != nil { value = String(value.dropLast(suffix.count)) }
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var remainingMinutes: String { "\(max(1, Int(ceil((duration - position) / 60)))) min left" }
}

extension PlaybackHistory {
    /// The playback record for a saved page, matched with the same URL normalization history uses.
    func entry(for item: FavoriteItem) -> PlaybackItem? {
        let url = Self.normalizedURL(item.url, service: item.service)
        return items.first { $0.service == item.service && $0.url == url }
    }
}
