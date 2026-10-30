import AppKit
import SwiftUI

/// One place to find anything: the local library first, then catalog titles, then source searches.
struct LibrarySearch: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore
    var onToggleSidebar: () -> Void = {}
    @AppStorage("catalogLanguages") private var languageSelection = "en,hi,mr"
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("discoveryFilter") private var discoveryFilter = ""
    @State private var clearsHistory = false
    @State private var query = ""
    @State private var youtube = YouTubeSearch()
    @State private var youtubeQuery = ""
    @State private var selectedTitle: CatalogTitle?
    @State private var notice: CatalogNotice?
    @State private var focusRequest = 1
    @AppStorage("searchScope") private var scope = SearchScope.all
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var services: [StreamingService] {
        StreamingService.ordered(serviceOrder).filter { store.services.contains($0) && visibleServices.split(separator: ",").contains(Substring($0.rawValue)) }
    }
    private var libraryMatches: [LibraryMatch] {
        var seen = Set<String>()
        let history = store.history.items
            .filter { $0.title.localizedStandardContains(term) || $0.displayTitle.localizedStandardContains(term) }
            .map(LibraryMatch.history)
        let saved = favorites.items.filter { $0.title.localizedStandardContains(term) }.map(LibraryMatch.saved)
        return (history + saved).filter { seen.insert($0.dedupeKey).inserted }.prefix(12).map { $0 }
    }
    private var catalogResults: [CatalogTitle] {
        guard catalog.resultQuery == term else { return [] }
        let allowed = Set(CatalogLanguage.selected(languageSelection).map(\.rawValue))
        let results = catalog.results.filter { allowed.contains($0.original_language ?? "") }
        switch scope {
        case .all: return results
        case .films: return results.filter { $0.kind == "movie" }
        case .series: return results.filter { $0.kind == "tv" }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Search").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                // Field and filters share one row, so results begin right under the field.
                HStack(spacing: 12) {
                    NativeSearchField(text: $query, prompt: "Films, series, YouTube, and your library", large: true, focusRequest: focusRequest)
                        .frame(height: 36)
                    if !term.isEmpty && catalog.configured {
                        Picker("Catalog results", selection: $scope) {
                            ForEach(SearchScope.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.large)
                    }
                    CatalogLanguageFilter(selection: $languageSelection).controlSize(.large)
                }
            }
            .frame(maxWidth: Layout.maxContentWidth, alignment: .leading)
            .padding(.horizontal, Layout.pageInset).padding(.top, Layout.pageTop).padding(.bottom, 18)
            .frame(maxWidth: .infinity)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                    if term.isEmpty { suggestions } else { results }
                }
                .frame(maxWidth: Layout.maxContentWidth, alignment: .leading)
                .padding(.horizontal, Layout.pageInset).padding(.vertical, 22)
                .frame(maxWidth: .infinity)
            }
        }
        .libraryCanvas()
        .catalogNotice($notice)
        .onAppear { focusRequest += 1 }
        .task(id: "\(term):\(catalog.configured)") {
            do { try await Task.sleep(for: .milliseconds(350)); try Task.checkCancellation(); await catalog.search(term) }
            catch { }
        }
        .task(id: term) {
            do {
                try await Task.sleep(for: .milliseconds(500))
                try Task.checkCancellation()
                youtubeQuery = term
                youtube.search(term)
            } catch { }
        }
        .task(id: "\(catalog.configured)|\(country)|\(languageSelection)|\(visibleServices)|\(discoveryFilter)") {
            await catalog.discover(country: country, sources: services, filter: services.first { $0.rawValue == discoveryFilter }, languages: CatalogLanguage.selected(languageSelection).map(\.rawValue))
        }
        .confirmationDialog("Clear recently watched history?", isPresented: $clearsHistory, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { store.history.clear() }
        } message: { Text("This removes local viewing history and Continue Watching. Your watchlist is kept.") }
        .sheet(item: $selectedTitle) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
    }

    // MARK: Before typing

    @ViewBuilder private var suggestions: some View {
        let recent = store.history.items.prefix(5)
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "Recently Watched") {
                    Button("Clear History…") { clearsHistory = true }.buttonStyle(.borderless)
                }
                VStack(spacing: 2) { ForEach(Array(recent)) { libraryRow(.history($0)) } }
            }
        }
        if catalog.configured, !catalog.discoveryFilms.isEmpty || !catalog.discoverySeries.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(catalog.discoveryScope?.personalized == false ? "Popular Now" : "On Your Services")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.poster.width, maximum: Layout.poster.width + 16), spacing: 16, alignment: .top)], alignment: .leading, spacing: 20) {
                    ForEach(Array(interleaved(catalog.discoveryFilms, catalog.discoverySeries).filter { CatalogLanguage.selected(languageSelection).map(\.rawValue).contains($0.original_language ?? "") }.prefix(18)), id: \.key) { title in
                        CardButton(action: { selectedTitle = title }, onDwell: { catalog.prefetch(title, country: country) })  { CatalogPoster(title: title, showsKind: true) }
                            .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) { selectedTitle = title }
                    }
                }
            }
        } else if catalog.discoveryLoading {
            ProgressView("Finding suggestions…").controlSize(.small)
        } else if let error = catalog.discoveryError {
            Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
        } else if !catalog.configured {
            catalogSetupHint
        }
        if recent.isEmpty && !catalog.configured {
            Text("Search your viewing history and watchlist, or search inside any of your sources.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func interleaved(_ first: [CatalogTitle], _ second: [CatalogTitle]) -> [CatalogTitle] {
        (0..<max(first.count, second.count)).flatMap { index in
            [index < first.count ? first[index] : nil, index < second.count ? second[index] : nil].compactMap { $0 }
        }
    }

    // MARK: Results

    @ViewBuilder private var results: some View {
        if !libraryMatches.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("In Your Library")
                VStack(spacing: 2) { ForEach(libraryMatches) { libraryRow($0) } }
            }
        }
        if catalog.configured {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: scope == .all ? "Films and Series" : scope.label) {
                    if catalog.isLoading { ProgressView().controlSize(.small).accessibilityLabel("Searching") }
                }
                if let error = catalog.error {
                    HStack(spacing: 10) {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                        Button("Try Again") { Task { await catalog.search(term) } }
                    }.font(.callout)
                } else if catalog.resultQuery == term && !catalog.isLoading && catalogResults.isEmpty {
                    Text(term.count < 2 ? "Keep typing to search the catalog." : "No \(scope == .all ? "films or series" : scope.label.lowercased()) in the selected languages match “\(term)”.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if catalogResults.isEmpty && catalog.isLoading {
                    PosterPlaceholders(count: 6)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.poster.width, maximum: Layout.poster.width + 16), spacing: 16, alignment: .top)], alignment: .leading, spacing: 20) {
                    ForEach(catalogResults, id: \.key) { title in
                        CardButton(action: { selectedTitle = title }, onDwell: { catalog.prefetch(title, country: country) })  { CatalogPoster(title: title, showsKind: scope == .all) }
                            .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) { selectedTitle = title }
                    }
                }
                if catalog.hasMoreSearch && catalog.resultQuery == term {
                    Button(catalog.isLoading ? "Loading…" : "Load More Results") { Task { await catalog.search(term, more: true) } }
                        .disabled(catalog.isLoading)
                    Text("Results are filtered by original language. Load more to find additional matches.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "YouTube Videos") {
                if youtubeQuery == term && youtube.loading { ProgressView().controlSize(.small).accessibilityLabel("Searching YouTube") }
                HeaderAction(title: "Open YouTube Search") { store.searchTitle(term, in: .youtube) }
            }
            if term.count < 2 {
                Text("Keep typing to search YouTube.").font(.callout).foregroundStyle(.secondary)
            } else if youtubeQuery == term, let error = youtube.error {
                Text(error).font(.callout).foregroundStyle(.secondary)
            } else if youtubeQuery == term && !youtube.results.isEmpty {
                Shelf {
                    ForEach(youtube.results) { video in
                        CardButton { store.open(video.url, in: .youtube) } label: {
                            WideCard(title: video.title, subtitle: video.channel.isEmpty ? "YouTube" : video.channel, artwork: video.artwork, service: .youtube)
                        }
                    }
                }
            } else {
                ProgressView("Searching YouTube…").controlSize(.small)
            }
        }
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Search Inside a Source", detail: "Opens the source’s own search") { EmptyView() }
            FlowChips(services: services) { store.searchTitle(term, in: $0) }
        }
        if !catalog.configured { catalogSetupHint }
    }

    private var catalogSetupHint: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkle.magnifyingglass").font(.title3).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Search films and series").font(.callout.weight(.semibold))
                Text("Add a catalog token in Settings for posters, availability, and episode dates.").font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            SettingsLink { Text("Open Settings…") }
        }
        .padding(14)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func libraryRow(_ match: LibraryMatch) -> some View {
        Button { open(match) } label: {
            HStack(spacing: 12) {
                ContentArtwork(url: match.artwork, service: match.service)
                    .frame(width: 72, height: 40).clipShape(.rect(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(match.title).font(.callout.weight(.medium)).lineLimit(1)
                    HStack(spacing: 5) {
                        ServiceBadge(service: match.service, size: 13)
                        Text(match.status).font(.subheadline).foregroundStyle(.secondary)
                        // Progress sits with the title it describes instead of stranded at the far edge.
                        if let progress = match.progress { ProgressLine(value: progress).frame(width: 72).padding(.leading, 4) }
                    }
                }
                Spacer(minLength: 8)
                if case .history = match { Color.clear.frame(width: 28, height: 20) }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle())
        .contextMenu {
            if case .history(let item) = match {
                Button("Remove from Recently Watched", role: .destructive) { withAnimation(.snappy) { store.history.remove(item) } }
            }
        }
        .overlay(alignment: .trailing) {
            if case .history(let item) = match {
                Button { withAnimation(.snappy) { store.history.remove(item) } } label: { Image(systemName: "xmark.circle").frame(width: 28, height: 28) }
                    .buttonStyle(.borderless).padding(.trailing, 8)
                    .help("Remove from Recently Watched").accessibilityLabel("Remove \(item.displayTitle) from Recently Watched")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func open(_ match: LibraryMatch) {
        switch match {
        case .history(let item): store.resume(item)
        case .saved(let item): store.open(item.url, in: item.service)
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
    var title: String { switch self { case .history(let item): item.displayTitle; case .saved(let item): item.title } }
    var artwork: URL? { switch self { case .history(let item): item.artwork; case .saved(let item): item.artwork } }
    var progress: Double? {
        if case .history(let item) = self, !item.completed, item.duration > 0 { return item.progress }
        return nil
    }
    var status: String {
        switch self {
        case .history(let item):
            if item.completed { return "\(item.service.displayName) · Watched" }
            return item.duration > 0 ? "\(item.service.displayName) · \(item.remainingMinutes)" : item.service.displayName
        case .saved(let item): return "\(item.service.displayName) · \(item.isWatched ? "Watched" : "In Watchlist")"
        }
    }
}

/// Highlights a full-width row on hover and press, like a source list.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowBody(configuration: configuration)
    }
    private struct RowBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .background(.quaternary.opacity(configuration.isPressed ? 0.8 : hovering ? 0.45 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}

/// Source chips that wrap onto as many rows as needed.
private struct FlowChips: View {
    let services: [StreamingService]
    let action: (StreamingService) -> Void
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
            ForEach(services) { service in
                Button { action(service) } label: { SourceChip(service: service) }
                    .buttonStyle(.plain)
                    .help("Search in \(service.displayName)")
            }
        }
    }
}
