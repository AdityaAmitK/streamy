import SwiftUI

/// One place to find anything: the library first, then catalog titles, YouTube, then each source's own search.
/// Mirrors the Mac's `LibrarySearch`.
struct SearchScreen: View {
    let workspace: MobileWorkspace
    @Binding var tab: AppTab
    @AppStorage("catalogLanguages") private var languageSelection = "en,hi,mr"
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("discoveryFilter") private var discoveryFilter = ""
    @AppStorage("searchScope") private var scope = SearchScope.all
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visibleServices = ServiceSelection.defaultVisible
    @State private var query = ""
    @State private var youtube = YouTubeSearch()
    @State private var youtubeQuery = ""
    @State private var notice: CatalogNotice?
    /// The query the person chose to search in every original language; the saved language filter is unchanged.
    @State private var allLanguagesQuery: String?

    private var catalog: CatalogStore { workspace.catalog }
    private var favorites: FavoritesStore { workspace.favorites }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var services: [StreamingService] { ServiceSelection.services(order: serviceOrder, visible: visibleServices) }
    private var searchesAllLanguages: Bool { allLanguagesQuery == term }
    private var gridColumns: [GridItem] { [GridItem(.adaptive(minimum: 104, maximum: 150), spacing: 14, alignment: .top)] }

    private var libraryMatches: [LibraryMatch] {
        let term = term
        var seen = Set<String>()
        var matches: [LibraryMatch] = []
        for item in workspace.history.items where item.title.localizedStandardContains(term) || item.displayTitle.localizedStandardContains(term) {
            let match = LibraryMatch.history(item)
            guard seen.insert(match.dedupeKey).inserted else { continue }
            matches.append(match)
            if matches.count == 12 { return matches }
        }
        for item in favorites.items where item.displayTitle.localizedStandardContains(term) {
            let match = LibraryMatch.saved(item)
            guard seen.insert(match.dedupeKey).inserted else { continue }
            matches.append(match)
            if matches.count == 12 { break }
        }
        return matches
    }

    private var catalogResults: [CatalogTitle] {
        guard catalog.resultQuery == term else { return [] }
        let allowed = Set(CatalogLanguage.selected(languageSelection).map(\.rawValue))
        let results = searchesAllLanguages ? catalog.results : catalog.results.filter { allowed.contains($0.original_language ?? "") }
        switch scope {
        case .all: return results
        case .films: return results.filter { $0.kind == "movie" }
        case .series: return results.filter { $0.kind == "tv" }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                    if term.isEmpty { suggestions } else { results }
                }
                .padding(.vertical, 12)
                .pageColumn()
            }
            .scrollDismissesKeyboard(.immediately)
            .libraryCanvas()
            .navigationTitle("Search")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Films, series, YouTube, your library")
            .searchScopes($scope, activation: .onSearchPresentation) {
                if catalog.available { ForEach(SearchScope.allCases) { Text($0.label).tag($0) } }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        CatalogLanguageToggles(selection: $languageSelection)
                    } label: { Label("Languages", systemImage: "globe") }
                }
            }
            .libraryDestinations(workspace)
        }
        .catalogNotice($notice)
        .task(id: "\(term):\(catalog.available)") {
            do { try await Task.sleep(for: .milliseconds(350)); try Task.checkCancellation(); await catalog.search(term) } catch { }
        }
        .task(id: term) {
            do {
                try await Task.sleep(for: .milliseconds(500))
                try Task.checkCancellation()
                youtubeQuery = term
                if !term.isEmpty { youtube.search(term) }
            } catch { }
        }
        .task(id: "\(catalog.available)|\(country)|\(languageSelection)|\(visibleServices)|\(discoveryFilter)") {
            await catalog.discover(country: country, sources: services, filter: services.first { $0.rawValue == discoveryFilter },
                                   languages: CatalogLanguage.selected(languageSelection).map(\.rawValue))
        }
    }

    private func titleMenu(_ title: CatalogTitle) -> CatalogTitleMenu {
        CatalogTitleMenu(title: title, catalog: catalog, favorites: favorites, country: country, services: services) { notice = $0 }
    }

    private func posterGrid(_ titles: [CatalogTitle], showsKind: Bool) -> some View {
        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 20) {
            ForEach(titles, id: \.key) { title in
                NavigationLink(value: title) { CatalogPoster(title: title, width: nil, showsKind: showsKind) }
                    .buttonStyle(PressableButtonStyle())
                    .contextMenu { titleMenu(title) }
            }
        }
    }

    // MARK: Before typing

    @ViewBuilder private var suggestions: some View {
        let recent = Array(workspace.history.items.prefix(5))
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("Recently Watched")
                VStack(spacing: 0) { ForEach(recent) { libraryRow(.history($0)) } }
            }
        }
        if catalog.available, !catalog.discoveryFilms.isEmpty || !catalog.discoverySeries.isEmpty {
            let allowed = CatalogLanguage.selected(languageSelection).map(\.rawValue)
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(catalog.discoveryScope?.personalized == false ? "Popular Now" : "On Your Services")
                posterGrid(Array(interleaved(catalog.discoveryFilms, catalog.discoverySeries).filter { allowed.contains($0.original_language ?? "") }.prefix(18)), showsKind: true)
            }
        } else if catalog.discoveryLoading {
            ProgressView("Finding suggestions…").frame(maxWidth: .infinity)
        } else if let error = catalog.discoveryError {
            Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
        } else if !catalog.available {
            catalogSetupHint
        }
    }

    private func interleaved(_ first: [CatalogTitle], _ second: [CatalogTitle]) -> [CatalogTitle] {
        (0..<max(first.count, second.count)).flatMap { index in
            [index < first.count ? first[index] : nil, index < second.count ? second[index] : nil].compactMap { $0 }
        }
    }

    // MARK: Results

    @ViewBuilder private var results: some View {
        let matches = libraryMatches
        if !matches.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("In Your Library")
                VStack(spacing: 0) { ForEach(matches) { libraryRow($0) } }
            }
        }
        if catalog.available { catalogSection }
        youtubeSection
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader("Search Inside a Source", detail: "Opens the app’s own search")
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(services) { service in
                        Button { NativePlayback.open(service.searchURL(for: term)) } label: { SourceChip(service: service) }
                            .buttonStyle(PressableButtonStyle())
                            .accessibilityLabel("Search \(service.displayName) for \(term)")
                    }
                }
            }
            .scrollIndicators(.never)
            .contentMargins(.horizontal, Layout.pageInset, for: .scrollContent)
            .padding(.horizontal, -Layout.pageInset)
        }
        if !catalog.available { catalogSetupHint }
    }

    private var scopeNoun: String { scope == .all ? "films or series" : scope.label.lowercased() }

    private var catalogSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: scope == .all ? "Films and Series" : scope.label, detail: searchesAllLanguages ? "All languages" : nil) {
                if catalog.isLoading { ProgressView().controlSize(.small).accessibilityLabel("Searching") }
            }
            if let error = catalog.error {
                HStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    Button("Try Again") { Task { await catalog.search(term) } }
                }
                .font(.subheadline)
            } else if catalog.resultQuery == term && !catalog.isLoading && catalogResults.isEmpty {
                if term.count < 2 {
                    Text("Keep typing to search the catalog.").font(.subheadline).foregroundStyle(.secondary)
                } else if searchesAllLanguages {
                    Text("No \(scopeNoun) match “\(term)”.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    languageRecovery
                }
            } else if catalogResults.isEmpty && catalog.isLoading {
                ShelfPlaceholders(count: 4)
            }
            posterGrid(catalogResults, showsKind: scope == .all)
            if catalog.hasMoreSearch && catalog.resultQuery == term && !catalogResults.isEmpty {
                loadMoreButton.frame(maxWidth: .infinity)
            }
        }
    }

    /// Names the active languages and offers a one-off search across all of them, which keeps the query.
    private var languageRecovery: some View {
        let languages = CatalogLanguage.selected(languageSelection).map(\.title).formatted(.list(type: .or))
        return NoticePanel {
            VStack(alignment: .leading, spacing: 10) {
                Text("No \(languages) \(scopeNoun) match “\(term)”.").font(.subheadline)
                HStack(spacing: 10) {
                    Button("Search All Languages") { allLanguagesQuery = term }.buttonStyle(.borderedProminent)
                    if catalog.hasMoreSearch { loadMoreButton }
                }
                Text("Results are filtered by original language. Searching all languages applies to this search only.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var loadMoreButton: some View {
        Button(catalog.isLoading ? "Loading…" : "Load More Results") { Task { await catalog.search(term, more: true) } }
            .buttonStyle(.bordered)
            .disabled(catalog.isLoading)
    }

    private var youtubeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            let finishedEmpty = term.count >= 2 && youtubeQuery == term && !youtube.loading && youtube.error == nil && youtube.results.isEmpty
            SectionHeader(title: "YouTube") {
                HeaderAction(title: "Open in YouTube") { NativePlayback.open(StreamingService.youtube.searchURL(for: term)) }
            }
            if term.count < 2 {
                Text("Keep typing to search YouTube.").font(.subheadline).foregroundStyle(.secondary)
            } else if youtubeQuery == term, let error = youtube.error {
                Text(error).font(.subheadline).foregroundStyle(.secondary)
            } else if youtubeQuery == term && !youtube.results.isEmpty {
                Shelf {
                    ForEach(youtube.results) { video in
                        Button { NativePlayback.open(video.url) } label: {
                            WideCard(title: video.title, subtitle: video.channel.isEmpty ? "YouTube" : video.channel, artwork: video.artwork, service: .youtube)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .contextMenu {
                            PlayOnDeviceMenu(title: video.title, url: video.url)
                            Button("Save to Watchlist", systemImage: "bookmark") {
                                favorites.add(title: video.title, service: .youtube, url: video.url, artwork: video.artwork)
                                notice = CatalogNotice(text: "Saved to Watchlist")
                            }
                            .disabled(favorites.contains(url: video.url))
                            ShareLink(item: video.url)
                        }
                    }
                }
            } else if finishedEmpty {
                Text("No YouTube videos found.").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ShelfPlaceholders(count: 3, wide: true)
            }
        }
    }

    private var catalogSetupHint: some View {
        NoticePanel {
            HStack(spacing: 12) {
                Image(systemName: "sparkle.magnifyingglass").font(.title3).foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Search films and series").font(.subheadline.weight(.semibold))
                    Text("Add a catalog token in Settings for posters, availability and episode dates.").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Settings") { tab = .settings }.buttonStyle(.bordered).controlSize(.small)
            }
        }
    }

    private func libraryRow(_ match: LibraryMatch) -> some View {
        HStack(spacing: 8) {
            Button { NativePlayback.open(match.url) } label: {
                HStack(spacing: 12) {
                    ContentArtwork(url: match.artwork, service: match.service)
                        .frame(width: 80, height: 45).clipShape(.rect(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(match.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        HStack(spacing: 5) {
                            ServiceBadge(service: match.service, size: 13)
                            Text(match.status).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let progress = match.progress { ProgressLine(value: progress).frame(width: 80).padding(.top, 2) }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle(scale: 0.98))
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens in \(match.service.displayName)")
            if !DeviceDirectory.shared.others.isEmpty {
                Menu {
                    ForEach(DeviceDirectory.shared.others) { device in
                        Button(device.name, systemImage: device.symbol) {
                            Task {
                                do {
                                    try await PlayRequests.send(title: match.title, url: match.url, to: device)
                                    notice = CatalogNotice(text: "Sent to \(device.name)")
                                } catch {
                                    notice = CatalogNotice(text: "Couldn’t send to \(device.name): \(error.localizedDescription)", isConfirmation: false)
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play \(match.title) on another device")
            } else {
                Image(systemName: "arrow.up.forward.app").font(.footnote).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .contextMenu {
            PlayOnDeviceMenu(title: match.title, url: match.url)
            ShareLink(item: match.url)
            if case .history(let item) = match {
                Divider()
                Button("Remove from History", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { workspace.history.remove(item) } }
            }
        }
    }
}

enum SearchScope: String, CaseIterable, Identifiable {
    case all, films, series
    var id: String { rawValue }
    var label: String { switch self { case .all: "All"; case .films: "Films"; case .series: "Series" } }
}

private enum LibraryMatch: Identifiable {
    case history(PlaybackItem)
    case saved(FavoriteItem)
    var id: String { switch self { case .history(let item): "h:\(item.id)"; case .saved(let item): "s:\(item.id)" } }
    @MainActor var dedupeKey: String {
        switch self {
        case .history(let item): "\(item.service.rawValue):\(item.url.absoluteString)"
        case .saved(let item): "\(item.service.rawValue):\(PlaybackHistory.normalizedURL(item.url, service: item.service).absoluteString)"
        }
    }
    var service: StreamingService { switch self { case .history(let item): item.service; case .saved(let item): item.service } }
    var url: URL { switch self { case .history(let item): item.url; case .saved(let item): item.url } }
    var title: String { switch self { case .history(let item): item.displayTitle; case .saved(let item): item.displayTitle } }
    var artwork: URL? { switch self { case .history(let item): item.artwork; case .saved(let item): item.artwork } }
    var progress: Double? {
        if case .history(let item) = self, !item.completed, item.hasPlausibleDuration { return item.progress }
        return nil
    }
    var status: String {
        switch self {
        case .history(let item):
            if item.completed { return "\(item.service.displayName) · Watched" }
            return item.hasPlausibleDuration ? "\(item.service.displayName) · \(item.remainingMinutes)" : item.service.displayName
        case .saved(let item): return "\(item.service.displayName) · \(item.isWatched ? "Watched" : "In Watchlist")"
        }
    }
}
