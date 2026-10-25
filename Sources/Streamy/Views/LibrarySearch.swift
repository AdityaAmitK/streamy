import AppKit
import SwiftUI

struct LibrarySearch: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore
    @State private var query = ""
    @State private var selectedTitle: CatalogTitle?
    @FocusState private var searchFocused: Bool
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var history: [PlaybackItem] { store.history.items.filter { $0.title.localizedCaseInsensitiveContains(term) } }
    private var saved: [FavoriteItem] { favorites.items.filter { $0.title.localizedCaseInsensitiveContains(term) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search titles, history, and watchlist", text: $query).textFieldStyle(.plain).focused($searchFocused)
                    .accessibilityLabel("Search titles, history, and watchlist")
                if !query.isEmpty { Button("Clear") { query = "" } }
            }.padding(16).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10)).padding(24)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if term.isEmpty {
                        ContentUnavailableView("Find something to watch", systemImage: "magnifyingglass", description: Text("Search your library or search directly inside a service."))
                    } else {
                        Text("Find in a source").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 155))], alignment: .leading) {
                            ForEach(store.services.filter { visibleServices.split(separator: ",").contains(Substring($0.rawValue)) }) { service in
                                Button { store.searchTitle(term, in: service) } label: { SourceChip(service: service) }.buttonStyle(.plain)
                            }
                        }
                        if !history.isEmpty {
                            Text("Viewing history").font(.title2.bold())
                            ForEach(history) { item in
                                Button { store.resume(item) } label: {
                                    HStack {
                                        ServiceBadge(service: item.service, size: 24)
                                        Text(item.title); Spacer(); Text(item.completed ? "Watched" : item.timeLabel).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                        if !saved.isEmpty {
                            Text("Watchlist").font(.title2.bold())
                            ForEach(saved) { item in
                                Button { store.open(item.url, in: item.service) } label: {
                                    HStack { ServiceBadge(service: item.service, size: 24); Text(item.title); Spacer() }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                        if catalog.configured {
                            HStack { Text("Movies and series").font(.title2.bold()); if catalog.isLoading { ProgressView().controlSize(.small) } }
                            if let error = catalog.error { Text(error).foregroundStyle(.red); Button("Retry") { Task { await catalog.search(term) } } }
                            if catalog.resultQuery == term && !catalog.isLoading && catalog.results.isEmpty && catalog.error == nil { Text("No catalog matches.").foregroundStyle(.secondary) }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 20)], alignment: .leading, spacing: 24) {
                                ForEach(catalog.resultQuery == term ? catalog.results : [], id: \.key) { title in
                                    Button { selectedTitle = title } label: {
                                        CatalogPoster(title: title).frame(maxWidth: .infinity, alignment: .leading)
                                    }.buttonStyle(.plain)
                                }
                            }
                        } else {
                            Text("Enable catalog discovery in Settings for posters, regional availability, and upcoming episode dates. Library and service search work without it.").foregroundStyle(.secondary)
                            SettingsLink { Text("Set up catalog") }
                        }
                    }
                }.padding(.horizontal, 24).padding(.bottom, 24)
            }
        }
        .background(.windowBackground)
        .onAppear { searchFocused = true }
        .task(id: "\(term):\(catalog.configured)") {
            do { try await Task.sleep(for: .milliseconds(400)); try Task.checkCancellation(); await catalog.search(term) }
            catch { }
        }
        .sheet(item: $selectedTitle) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
    }
}

private extension PlaybackItem {
    var timeLabel: String { Duration.seconds(position).formatted(.time(pattern: .hourMinuteSecond)) }
}

struct CatalogDetail: View {
    let title: CatalogTitle
    let catalog: CatalogStore
    let store: WebViewStore
    let favorites: FavoritesStore
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var availability: RegionalAvailability?
    @State private var destinationResult: DestinationResult?
    @State private var loadedCountry = ""
    @State private var loadID = UUID()
    @State private var loading = true
    @State private var error: String?
    @State private var showsGuide = false
    @State private var expandedSynopsis = false
    @State private var savedMessage: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack { Text("Film & series details").font(.callout).foregroundStyle(.secondary); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }.padding(.horizontal, 24).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .top, spacing: 22) {
                        ContentArtwork(url: title.artwork, service: nil).frame(width: 130, height: 195).clipShape(.rect(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 13) {
                            Text(title.displayTitle).font(.system(size: 28, weight: .bold)).fixedSize(horizontal: false, vertical: true)
                            Text("\(title.year) · \(title.kind == "tv" ? "Series" : "Film")").font(.callout).foregroundStyle(.secondary)
                            if title.kind == "tv" {
                                Button(catalog.followed.contains(where: { $0.key == title.key }) ? "Following series" : "Follow series") { catalog.toggleFollow(title) }.controlSize(.large)
                            }
                            if availability?.link != nil {
                                Button { showsGuide = true } label: { Label("Choose provider", systemImage: "play.fill") }.buttonStyle(.borderedProminent).controlSize(.large)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let overview = title.overview, !overview.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(overview).font(.callout).lineSpacing(3).lineLimit(expandedSynopsis ? nil : 4).textSelection(.enabled)
                            Button(expandedSynopsis ? "Less" : "Read more") { expandedSynopsis.toggle() }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        HStack { Text("Available in \(country)").font(.headline); Spacer(); if loading { ProgressView().controlSize(.small) } }
                        if let error { Text(error).foregroundStyle(.secondary); Button("Retry") { Task { await load() } } }
                        else if let result = destinationResult {
                            ForEach(result.options) { option in destinationRow(option) }
                            if result.options.isEmpty { Text("No current destinations reported for this country.").foregroundStyle(.secondary) }
                            HStack {
                                Text(result.stale ? "Saved links · may be out of date" : "Links checked \(result.fetchedAt.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("Refresh links (1 request)") { Task { await load(refresh: true) } }.font(.caption).disabled(loading)
                            }
                            if let note = result.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                        }
                        else if let availability {
                            providerRow("Subscription", availability.flatrate)
                            providerRow("Free", availability.free)
                            providerRow("With ads", availability.ads)
                            providerRow("Rent", availability.rent)
                            providerRow("Buy", availability.buy)
                            Text("Choose provider for title links, or use Find to search directly in a source.").font(.caption).foregroundStyle(.secondary)
                        } else if !loading { Text("No providers reported for this country.").foregroundStyle(.secondary) }
                    }
                    if let savedMessage { Text(savedMessage).font(.caption).foregroundStyle(.secondary) }
                    if let error = catalog.error { Text(error).font(.caption).foregroundStyle(.red) }
                }.padding(24)
            }
            Divider()
            HStack {
                Menu("Find in another source") {
                    ForEach(store.services) { service in Button(service.displayName) { store.searchTitle(title.displayTitle, in: service); dismiss() } }
                }.fixedSize()
                Spacer()
                Menu {
                    ForEach(destinationResult?.options ?? []) { option in
                        if let source = store.source(for: option), let url = option.url {
                            Button("\(option.service.name) · \(option.description)") {
                                savedMessage = favorites.add(title: title.displayTitle, service: source, url: url, artwork: title.artwork) ? "Saved the exact provider link." : "Already saved."
                            }
                        }
                    }
                    Menu("Save a source search") { ForEach(store.services) { service in
                        Button(service.displayName) {
                            savedMessage = favorites.add(title: title.displayTitle, service: service, url: service.searchURL(for: title.displayTitle), artwork: title.artwork) ? "Saved a search in \(service.displayName)." : "Already saved."
                        }
                    } }
                } label: { Label("Save to Watchlist", systemImage: "bookmark") }.fixedSize()
            }.padding(18)
        }.frame(width: 640, height: 680)
        .task(id: "\(country):\(catalog.destinations.revision)") { await load() }
        .sheet(isPresented: $showsGuide) { if let link = availability?.link { CatalogWatchGuide(url: link, store: store, onOpen: { dismiss() }) } }
    }
    @ViewBuilder private func providerRow(_ label: String, _ providers: [CatalogProvider]?) -> some View {
        if let providers, !providers.isEmpty {
            ForEach(providers) { provider in
                HStack(spacing: 12) {
                    if let service = store.services.first(where: { $0.matchesCatalogProvider(provider.provider_name) }) {
                        ServiceBadge(service: service, size: 32)
                        VStack(alignment: .leading, spacing: 4) { Text(provider.provider_name).font(.callout.weight(.semibold)); Text(label).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Button("Find") { store.searchTitle(title.displayTitle, in: service); dismiss() }.help("Search for this title in \(service.displayName)")
                    } else {
                        Image(systemName: "play.tv").frame(width: 32).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) { Text(provider.provider_name).font(.callout.weight(.medium)); Text(label).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if availability?.link != nil { Button("Provider links") { showsGuide = true } }
                    }
                }.padding(12).background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 9))
            }
        }
    }
    private func destinationRow(_ option: StreamingDestination) -> some View {
        HStack(spacing: 12) {
            if let source = store.source(for: option) { ServiceBadge(service: source, size: 32) }
            else { Image(systemName: "play.tv").frame(width: 32).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 4) {
                Text(option.service.name).font(.callout.weight(.semibold))
                Text(option.description).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let source = store.source(for: option), let url = option.url {
                Button { savedMessage = favorites.add(title: title.displayTitle, service: source, url: url, artwork: title.artwork) ? "Saved the exact provider link to Watchlist." : "Already saved." } label: { Image(systemName: "bookmark") }.help("Save this provider link").accessibilityLabel("Save \(option.service.name) link")
            }
            Button(store.source(for: option) == nil ? "Open in browser" : "Open") { store.openDestination(option); dismiss() }.buttonStyle(.borderedProminent)
        }.padding(12).background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 9))
    }

    private func load(refresh: Bool = false) async {
        let id = UUID(); loadID = id
        let requestedCountry = country
        loading = true; error = nil; availability = nil
        let usesDestinations = catalog.destinations.configured || catalog.destinations.hasCached(title)
        if !usesDestinations || loadedCountry != requestedCountry { destinationResult = nil }
        defer { if loadID == id { loading = false } }
        do {
            if usesDestinations {
                let result = try await catalog.destinations.lookup(title, country: requestedCountry, refresh: refresh)
                guard !Task.isCancelled, loadID == id, country == requestedCountry else { return }
                destinationResult = result; loadedCountry = requestedCountry
            } else {
                let result = try await catalog.availability(for: title, country: requestedCountry)
                guard !Task.isCancelled, loadID == id, country == requestedCountry else { return }
                availability = result
            }
        } catch { if !Task.isCancelled && loadID == id { self.error = error.localizedDescription } }
    }

}

struct CatalogAttribution: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 14) {
                if let url = Bundle.main.url(forResource: "tmdb", withExtension: "png", subdirectory: "ServiceIcons"), let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 65, height: 30).accessibilityLabel("TMDB")
                }
                Link("TMDB", destination: URL(string: "https://www.themoviedb.org")!)
                Link("Availability by JustWatch", destination: URL(string: "https://www.justwatch.com")!)
            }
            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
