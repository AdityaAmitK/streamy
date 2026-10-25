import AppKit
import SwiftUI

/// One place to find anything: the local library first, then catalog titles, then source searches.
struct LibrarySearch: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore
    @State private var query = ""
    @State private var selectedTitle: CatalogTitle?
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
        switch scope {
        case .all: return catalog.results
        case .films: return catalog.results.filter { $0.kind == "movie" }
        case .series: return catalog.results.filter { $0.kind == "tv" }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                NativeSearchField(text: $query, prompt: "Films, series, history, and watchlist", large: true, focusRequest: focusRequest)
                    .frame(maxWidth: 680)
                if !term.isEmpty && catalog.configured {
                    Picker("Catalog results", selection: $scope) {
                        ForEach(SearchScope.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            .padding(.horizontal, Layout.pageInset).padding(.top, 22).padding(.bottom, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                    if term.isEmpty { suggestions } else { results }
                }
                .frame(maxWidth: Layout.maxContentWidth, alignment: .leading)
                .padding(.horizontal, Layout.pageInset).padding(.vertical, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(.windowBackground)
        .onAppear { focusRequest += 1 }
        .task(id: "\(term):\(catalog.configured)") {
            do { try await Task.sleep(for: .milliseconds(350)); try Task.checkCancellation(); await catalog.search(term) }
            catch { }
        }
        .sheet(item: $selectedTitle) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
    }

    // MARK: Before typing

    @ViewBuilder private var suggestions: some View {
        let recent = store.history.items.prefix(5)
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("Recently Watched")
                VStack(spacing: 2) { ForEach(Array(recent)) { libraryRow(.history($0)) } }
            }
        }
        if catalog.configured, !catalog.discoveryFilms.isEmpty || !catalog.discoverySeries.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(catalog.discoveryScope?.personalized == false ? "Popular Now" : "On Your Services")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.poster.width, maximum: Layout.poster.width + 16), spacing: 16, alignment: .top)], alignment: .leading, spacing: 20) {
                    ForEach(Array(interleaved(catalog.discoveryFilms, catalog.discoverySeries).prefix(18)), id: \.key) { title in
                        Button { selectedTitle = title } label: { CatalogPoster(title: title, showsKind: true) }.buttonStyle(.plain)
                    }
                }
            }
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
                    Text(term.count < 2 ? "Keep typing to search the catalog." : "No \(scope == .all ? "films or series" : scope.label.lowercased()) match “\(term)”.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if catalogResults.isEmpty && catalog.isLoading {
                    PosterPlaceholders(count: 6)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.poster.width, maximum: Layout.poster.width + 16), spacing: 16, alignment: .top)], alignment: .leading, spacing: 20) {
                    ForEach(catalogResults, id: \.key) { title in
                        Button { selectedTitle = title } label: { CatalogPoster(title: title, showsKind: scope == .all) }.buttonStyle(.plain)
                    }
                }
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
                VStack(alignment: .leading, spacing: 2) {
                    Text(match.title).font(.callout.weight(.medium)).lineLimit(1)
                    HStack(spacing: 5) {
                        ServiceBadge(service: match.service, size: 13)
                        Text(match.status).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if let progress = match.progress { ProgressLine(value: progress).frame(width: 80) }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle())
        .accessibilityElement(children: .combine)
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
