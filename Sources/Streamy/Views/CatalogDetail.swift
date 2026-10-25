import AppKit
import SwiftUI

/// Title details. Opening this sheet is the only place a paid destination lookup can happen;
/// `load` keeps the existing cache, cooldown, and request-sharing behavior of the destinations store.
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

    private var regionName: String { Locale.current.localizedString(forRegionCode: country) ?? country }
    private var following: Bool { catalog.followed.contains { $0.key == title.key } }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    if let overview = title.overview, !overview.isEmpty { synopsis(overview) }
                    whereToWatch
                    if let savedMessage { Label(savedMessage, systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary) }
                    if let error = catalog.error { Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary) }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(width: 620, height: 660)
        .task(id: "\(country):\(catalog.destinations.revision)") { await load() }
        .sheet(isPresented: $showsGuide) { if let link = availability?.link { CatalogWatchGuide(url: link, store: store, onOpen: { dismiss() }) } }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 20) {
            ContentArtwork(url: title.artwork, service: nil)
                .frame(width: 128, height: 192)
                .clipShape(.rect(cornerRadius: 9, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.primary.opacity(0.06)) }
            VStack(alignment: .leading, spacing: 10) {
                Text(title.displayTitle).font(.title.weight(.bold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text([title.year, title.kindLabel].filter { !$0.isEmpty }.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    if availability?.link != nil {
                        Button { showsGuide = true } label: { Label("Choose Provider", systemImage: "play.fill") }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    if title.kind == "tv" {
                        Button { catalog.toggleFollow(title) } label: {
                            Label(following ? "Following" : "Follow Series", systemImage: following ? "checkmark" : "plus")
                        }
                        .controlSize(.large)
                        .help(following ? "Stop following this series" : "Show upcoming episodes on Home")
                    }
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func synopsis(_ overview: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(overview).font(.body).lineSpacing(2).lineLimit(expandedSynopsis ? nil : 4).textSelection(.enabled)
            if overview.count > 280 {
                Button(expandedSynopsis ? "Show Less" : "Show More") { expandedSynopsis.toggle() }
                    .buttonStyle(.borderless).font(.callout)
            }
        }
    }

    private var whereToWatch: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Where to Watch", detail: regionName) {
                if loading { ProgressView().controlSize(.small).accessibilityLabel("Loading availability") }
            }
            if let error {
                HStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    Button("Try Again") { Task { await load() } }
                }.font(.callout)
            } else if let result = destinationResult {
                VStack(spacing: 6) { ForEach(result.options) { option in destinationRow(option) } }
                if result.options.isEmpty { Text("No current links are reported for \(regionName).").font(.callout).foregroundStyle(.secondary) }
                HStack {
                    Text(result.stale ? "Saved links · may be out of date" : "Links checked \(result.fetchedAt.formatted(.relative(presentation: .named)))")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh Links (1 request)") { Task { await load(refresh: true) } }
                        .buttonStyle(.borderless).font(.caption).disabled(loading)
                }
                if let note = result.note { Text(note).font(.caption).foregroundStyle(.secondary) }
            } else if let availability {
                VStack(spacing: 6) {
                    providerRows("Subscription", availability.flatrate)
                    providerRows("Free", availability.free)
                    providerRows("With ads", availability.ads)
                    providerRows("Rent", availability.rent)
                    providerRows("Buy", availability.buy)
                }
                Text("Find searches inside the source. Choose Provider opens a title link when one is available.").font(.caption).foregroundStyle(.secondary)
            } else if !loading {
                Text("No providers are reported for \(regionName).").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Menu("Find in Source") {
                ForEach(store.services) { service in Button(service.displayName) { store.searchTitle(title.displayTitle, in: service); dismiss() } }
            }
            .fixedSize()
            Menu {
                ForEach(destinationResult?.options ?? []) { option in
                    if let source = store.source(for: option), let url = option.url {
                        Button("\(option.service.name) · \(option.description)") {
                            savedMessage = favorites.add(title: title.displayTitle, service: source, url: url, artwork: title.artwork) ? "Saved the exact provider link." : "Already in your watchlist."
                        }
                    }
                }
                Menu("Save a Source Search") {
                    ForEach(store.services) { service in
                        Button(service.displayName) {
                            savedMessage = favorites.add(title: title.displayTitle, service: service, url: service.searchURL(for: title.displayTitle), artwork: title.artwork) ? "Saved a search in \(service.displayName)." : "Already in your watchlist."
                        }
                    }
                }
            } label: { Label("Save to Watchlist", systemImage: "bookmark") }
                .fixedSize()
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    @ViewBuilder private func providerRows(_ label: String, _ providers: [CatalogProvider]?) -> some View {
        if let providers, !providers.isEmpty {
            ForEach(providers) { provider in
                HStack(spacing: 12) {
                    if let service = store.services.first(where: { $0.matchesWatchProvider(provider.provider_name) }) {
                        ServiceBadge(service: service, size: 30)
                        providerText(provider.provider_name, label)
                        Spacer()
                        Button("Find") { store.searchTitle(title.displayTitle, in: service); dismiss() }.help("Search for this title in \(service.displayName)")
                    } else {
                        Image(systemName: "play.tv").frame(width: 30).foregroundStyle(.secondary)
                        providerText(provider.provider_name, label)
                        Spacer()
                        if availability?.link != nil { Button("Provider Links") { showsGuide = true } }
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
    }

    private func providerText(_ name: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.callout.weight(.semibold))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func destinationRow(_ option: StreamingDestination) -> some View {
        let source = store.source(for: option)
        return HStack(spacing: 12) {
            if let source { ServiceBadge(service: source, size: 30) }
            else { Image(systemName: "play.tv").frame(width: 30).foregroundStyle(.secondary) }
            providerText(option.service.name, option.description)
            Spacer()
            if let source, let url = option.url {
                Button {
                    savedMessage = favorites.add(title: title.displayTitle, service: source, url: url, artwork: title.artwork) ? "Saved the exact provider link to your watchlist." : "Already in your watchlist."
                } label: { Image(systemName: favorites.contains(url: url) ? "bookmark.fill" : "bookmark") }
                    .buttonStyle(.borderless)
                    .help("Save this link to your watchlist").accessibilityLabel("Save \(option.service.name) link")
            }
            Button(source == nil ? "Open in Browser" : "Open") { store.openDestination(option); dismiss() }.buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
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

/// Shown only in Settings → Credits.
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
