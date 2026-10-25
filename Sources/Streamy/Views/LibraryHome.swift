import SwiftUI

struct ContentArtwork: View {
    let url: URL?
    let service: StreamingService?
    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image { image.resizable().scaledToFill() }
            else { Rectangle().fill(.quaternary).overlay { if let service { ServiceBadge(service: service, size: 38) } else { Image(systemName: "film").font(.largeTitle).foregroundStyle(.secondary) } } }
        }.clipped().accessibilityHidden(true)
    }
}

struct SourceChip: View {
    let service: StreamingService
    var body: some View {
        HStack(spacing: 8) { ServiceBadge(service: service, size: 24); Text(service.displayName).font(.callout.weight(.medium)) }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(.quaternary.opacity(0.35), in: Capsule())
            .contentShape(Capsule())
    }
}

struct CatalogPoster: View {
    let title: CatalogTitle
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ContentArtwork(url: title.artwork, service: nil).frame(width: 146, height: 218).clipShape(.rect(cornerRadius: 9))
            Text(title.displayTitle).font(.callout.weight(.medium)).lineLimit(1)
            Text(title.year).font(.caption).foregroundStyle(.secondary)
        }.frame(width: 146, alignment: .leading).contentShape(Rectangle())
    }
}

struct LibraryHome: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visible = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var selectedTitle: CatalogTitle?
    private var services: [StreamingService] { StreamingService.ordered(serviceOrder).filter { store.services.contains($0) && visible.split(separator: ",").contains(Substring($0.rawValue)) } }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .center) {
                    Text("Home").font(.system(size: 28, weight: .bold))
                    Spacer()
                    Button { store.showSearch() } label: {
                        HStack(spacing: 9) { Image(systemName: "magnifyingglass"); Text("Find a film or series"); Spacer(minLength: 35); Text("⌘K").font(.caption) }
                            .foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 10)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain).fixedSize()
                }
                if let item = store.history.continuing.first { ResumeFeature(item: item, store: store) }
                if store.history.continuing.count > 1 { resumeShelf }
                sources
                if !favorites.items.isEmpty { watchlist }
                if catalog.configured { discovery }
                else if store.history.continuing.isEmpty && favorites.items.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Start with a source above").font(.title2.weight(.semibold))
                        Text("Your films and episodes will be ready to resume here.").foregroundStyle(.secondary)
                        SettingsLink { Text("Enable film and series discovery") }
                    }.padding(24).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
                }
                if !catalog.upcoming.isEmpty { upcoming }
                if !catalog.followed.isEmpty { following }
                if let error = store.history.error { Text(error).foregroundStyle(.red).font(.caption) }
            }.frame(maxWidth: 1180).padding(.horizontal, 32).padding(.top, 24).padding(.bottom, 32).frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: "\(country):\(catalog.configured)") { await catalog.discover(country: country) }
        .task(id: "\(catalog.configured):\(catalog.followed.map(\.key).joined(separator: ","))") { await catalog.refreshUpcoming() }
        .sheet(item: $selectedTitle) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
    }
    private var sources: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) { ForEach(services) { service in Button { store.select(service) } label: { SourceChip(service: service) }.buttonStyle(.plain) } }
            }.scrollIndicators(.hidden)
            Button { store.showsSources = true } label: { Image(systemName: "plus").frame(width: 34, height: 34).background(.quaternary.opacity(0.35), in: Circle()) }.buttonStyle(.plain).help("Add or manage sources").accessibilityLabel("Add or manage sources")
        }
    }
    private var discovery: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Explore films").font(.title3.weight(.semibold)); Spacer()
                if catalog.discoveryLoading { ProgressView().controlSize(.small) }
                Button("Search all") { store.showSearch() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            if !catalog.discovery.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(catalog.discovery, id: \.key) { title in Button { selectedTitle = title } label: { CatalogPoster(title: title) }.buttonStyle(.plain) }
                    }.padding(.bottom, 4)
                }.scrollIndicators(.hidden)
            } else if let error = catalog.discoveryError {
                HStack { Text(error).font(.callout).foregroundStyle(.secondary); Button("Retry") { Task { await catalog.discover(country: country, force: true) } } }
            } else if !catalog.discoveryLoading { Text("No films are currently reported. Try Search.").foregroundStyle(.secondary) }
        }
    }
    private var watchlist: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Text("Your watchlist").font(.title3.weight(.semibold)); Spacer(); Button("See all") { store.showWatchlist() }.buttonStyle(.plain).foregroundStyle(.secondary) }
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(favorites.items.prefix(12)) { item in
                        Button { store.open(item.url, in: item.service) } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                ContentArtwork(url: item.artwork ?? store.history.items.first(where: { $0.url == item.url })?.artwork, service: item.service).frame(width: 212, height: 120).clipShape(.rect(cornerRadius: 8))
                                Text(item.title).font(.callout.weight(.medium)).lineLimit(2)
                                Text(item.service.displayName).font(.caption).foregroundStyle(.secondary)
                            }.frame(width: 212, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }
    private var resumeShelf: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Also watching").font(.title3.weight(.semibold))
            ScrollView(.horizontal) {
                HStack(spacing: 16) {
                    ForEach(store.history.continuing.dropFirst().prefix(8)) { item in
                        Button { store.resume(item) } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                ContentArtwork(url: item.artwork, service: item.service).frame(width: 212, height: 120).clipShape(.rect(cornerRadius: 8))
                                Text(item.displayTitle).font(.callout.weight(.medium)).lineLimit(2)
                                ProgressView(value: item.progress).tint(.accentColor)
                            }.frame(width: 212)
                        }.buttonStyle(.plain)
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }
    private var upcoming: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Coming up").font(.title3.weight(.semibold))
            ForEach(catalog.upcoming.prefix(4)) { episode in
                Button { selectedTitle = episode.series } label: {
                    HStack(spacing: 12) {
                        ContentArtwork(url: episode.series.artwork, service: nil).frame(width: 38, height: 54).clipShape(.rect(cornerRadius: 4))
                        VStack(alignment: .leading, spacing: 4) { Text(episode.series.displayTitle).font(.headline); Text("S\(episode.season) · E\(episode.episode) · \(episode.name)").font(.caption).foregroundStyle(.secondary) }
                        Spacer(); Text(episode.airDate).font(.callout).foregroundStyle(.secondary)
                    }.padding(12).background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain)
            }
            Text("Announced air dates; availability may differ in your country.").font(.caption).foregroundStyle(.secondary)
        }
    }
    private var following: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Series you follow").font(.title3.weight(.semibold))
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(catalog.followed) { title in Button { selectedTitle = title } label: { CatalogPoster(title: title) }.buttonStyle(.plain).contextMenu { Button("Unfollow") { catalog.toggleFollow(title) } } }
                }
            }.scrollIndicators(.hidden)
            if let error = catalog.upcomingError { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

private struct ResumeFeature: View {
    let item: PlaybackItem
    let store: WebViewStore
    @State private var narrow = false
    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 700
            Group {
                if wide {
                    HStack(spacing: 0) { artwork.frame(width: geometry.size.width * 0.54); information.padding(28).frame(maxWidth: .infinity, alignment: .leading) }
                } else {
                    VStack(spacing: 0) { artwork.frame(height: 150); information.padding(20).frame(maxWidth: .infinity, alignment: .leading) }
                }
            }.background(Color(nsColor: .controlBackgroundColor)).clipShape(.rect(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.06)) }
        }.onGeometryChange(for: Bool.self) { $0.size.width < 700 } action: { narrow = $0 }
            .frame(height: narrow ? 420 : 310)
    }
    private var artwork: some View {
        Button { store.resume(item) } label: { ContentArtwork(url: item.artwork, service: item.service).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("Resume \(item.displayTitle)")
    }
    private var information: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Continue watching").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Menu { Button("Remove from Continue Watching", role: .destructive) { store.history.remove(item) } } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Title options")
            }
            Text(item.displayTitle).font(.system(size: 25, weight: .semibold)).lineLimit(2)
            HStack(spacing: 7) { ServiceBadge(service: item.service, size: 18); Text(item.service.displayName).font(.callout).foregroundStyle(.secondary) }
            ProgressView(value: item.progress).tint(.accentColor)
            HStack {
                Button { store.resume(item) } label: { Label("Resume", systemImage: "play.fill").padding(.horizontal, 10) }.buttonStyle(.borderedProminent).controlSize(.large)
                Text(item.remainingMinutes).font(.caption).foregroundStyle(.secondary)
            }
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
